//! `ObjectSpace::WeakMap` and `ObjectSpace::WeakKeyMap`. A map is an `RWeakMap`,
//! whose entries live in a `WeakMapTable` only it points at, so nothing in Ruby can
//! reach the table itself. A WeakMap holds both halves of an entry weakly, and an
//! entry is gone once either half's object dies. A WeakKeyMap holds its values
//! strongly, so only the key's death ends an entry, and its keys compare by `eql?`:
//! Ruby computes the hash and checks `eql?` on the candidates this hands back.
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
    /// A WeakKeyMap's: its table keeps values alive.
    strong_values: bool = false,

    /// `ObjectSpace::WeakMap.allocate`
    fn alloc(rt: *Runtime, class: Value) Error!Value {
        return allocWith(rt, class, false);
    }

    /// `ObjectSpace::WeakKeyMap.allocate`
    fn allocKeyMap(rt: *Runtime, class: Value) Error!Value {
        return allocWith(rt, class, true);
    }

    fn allocWith(rt: *Runtime, class: Value, strong_values: bool) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        const words = try rt.heap.allocCell(@sizeOf(RWeakMap));
        const m: *RWeakMap = @ptrCast(words.ptr);
        m.* = .{ .header = .{ .bits = .embedded(.weak_map, cls.get()), .class = cls.get() }, .strong_values = strong_values };
        return Value.fromHeapPtr(m);
    }
};

/// `Primitive.rb_weakmap_setup(klass)`: `ObjectSpace::WeakMap` allocates `RWeakMap`s.
pub fn primSetup(rt: *Runtime, klass: Value) Error!Value {
    try rt.defineAllocFunc(klass, RWeakMap.alloc);
    return Value.qnil;
}

/// `Primitive.rb_wkmap_setup(klass)`: `ObjectSpace::WeakKeyMap` allocates ones that
/// hold their values strongly.
pub fn primKeySetup(rt: *Runtime, klass: Value) Error!Value {
    try rt.defineAllocFunc(klass, RWeakMap.allocKeyMap);
    return Value.qnil;
}

pub const WeakMapTable = struct {
    header: ObjectHeader,
    cap: u32,
    /// Entries that aren't empty, deleted and dead ones included: what a probe walks past.
    used: u32,
    /// Values are references the collector traces, not weak slots (WeakKeyMap).
    strong_values: bool,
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

    fn init(rt: *Runtime, cap: u32, strong_values: bool) !Value {
        std.debug.assert(std.math.isPowerOfTwo(cap));
        const words = try rt.heap.allocCell(cellSize(cap));
        const t: *WeakMapTable = @ptrCast(words.ptr);
        t.* = .{ .header = .{ .bits = .{ .layout = .weak_map_table } }, .cap = cap, .used = 0, .strong_values = strong_values };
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

    /// The keys of every entry not deleted, and the values too unless they are held
    /// strongly: a collector clears the ones whose object died and repoints the rest.
    pub fn forEachWeakRef(self: *WeakMapTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.entries()) |*e| {
            if (e.meta & Entry.occupied == 0 or e.meta & Entry.deleted != 0) continue;
            if (e.key.isHeapObject()) visit(ctx, &e.key);
            if (!self.strong_values and e.value.isHeapObject()) visit(ctx, &e.value);
        }
    }

    /// A WeakKeyMap's values, which the collector traces like any reference. A key
    /// dying is only known after the trace, so its value lives one collection more
    /// and is let go by the next, which finds the key cleared.
    pub fn forEachStrongRef(self: *WeakMapTable, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        if (!self.strong_values) return;
        for (self.entries()) |*e| {
            if (e.meta & Entry.occupied == 0 or e.meta & Entry.deleted != 0) continue;
            if (e.meta & Entry.key_heap != 0 and !e.key.isHeapObject()) {
                e.value = Value.qnil;
                continue;
            }
            if (e.value.isHeapObject()) visit(ctx, &e.value);
        }
    }

    /// The live entries on `hash`'s probe path whose stored hash matches.
    fn countWithHash(self: *WeakMapTable, hash: u64) u32 {
        var n: u32 = 0;
        const mask = self.cap - 1;
        var i = probeStart(hash, mask);
        var d: u32 = 0;
        while (true) {
            const e = &self.entries()[i];
            if (e.meta & Entry.occupied == 0) return n;
            if (e.isLive() and e.meta & Entry.hash_mask == hash & Entry.hash_mask) n += 1;
            d += 1;
            i = (i + d) & mask;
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
    const fresh = scope.holdRef(try WeakMapTable.init(rt, cap, map.get().cast(RWeakMap).strong_values));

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
    return asetHashed(rt, &map, &key, &value, hashOf(key.get()));
}

/// Stores `value` for the entry whose key is `key` itself, or adds one.
fn asetHashed(rt: *Runtime, map: anytype, key: anytype, value: anytype, hash: u64) Error!Value {
    if (tableOf(map.get())) |t| {
        if (t.find(key.get(), hash)) |e| {
            e.meta = (e.meta & ~WeakMapTable.Entry.value_heap) | heapFlags(Value.qnil, value.get());
            rt.heap.writeRef(Value.fromHeapPtr(t), &e.value, value.get());
            return value.get();
        }
    }

    const t = try ensureRoom(rt, map);
    const e = t.freeEntry(hash);
    if (e.meta & WeakMapTable.Entry.occupied == 0) t.used += 1;
    e.meta = (hash & WeakMapTable.Entry.hash_mask) | WeakMapTable.Entry.occupied | heapFlags(key.get(), value.get());
    rt.heap.writeRef(Value.fromHeapPtr(t), &e.key, key.get());
    rt.heap.writeRef(Value.fromHeapPtr(t), &e.value, value.get());
    return value.get();
}

/// `Primitive.rb_weakmap_delete(map, key)` -> the value that was stored, or nil.
pub fn primDelete(rt: *Runtime, map: Value, key: Value) Error!Value {
    return deleteHashed(rt, map, key, hashOf(key));
}

fn deleteHashed(rt: *Runtime, map: Value, key: Value, hash: u64) Error!Value {
    if (map.isFrozen()) return rt.raiseFrozen(map);
    const t = tableOf(map) orelse return Value.qnil;
    const e = t.find(key, hash) orelse return Value.qnil;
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

/// A WeakKeyMap key's hash, from the Integer Ruby's `hash` gave.
fn keyMapHash(rt: *Runtime, h: Value) Error!u64 {
    if (!h.isFixnum()) return rt.raiseWith(rt.eTypeError, "hash must be an Integer");
    return object.mix64(@bitCast(h.toInt()));
}

/// `Primitive.rb_wkmap_collectable(key)`: whether `key` can be a WeakKeyMap key.
pub fn primKeyCollectable(_: *Runtime, key: Value) Error!Value {
    return Value.fromBool(key.isHeapObject() and !key.isSymbol());
}

/// `Primitive.rb_wkmap_candidates(map, hash)` -> `[key, value, ...]`: the entries
/// whose key hashed the same, for Ruby to pick the `eql?` one from.
pub fn primKeyCandidates(rt: *Runtime, map_arg: Value, h: Value) Error!Value {
    const hash = try keyMapHash(rt, h);
    const scope = rt.newScope();
    defer scope.release();
    const map = scope.holdRef(map_arg);
    const n = if (tableOf(map.get())) |t| t.countWithHash(hash) else 0;
    const out = scope.hold(RArray, try RArray.init(rt, @as(usize, n) * 2, rt.cArray));
    // The allocation may have collected, which only removes entries, so they fit.
    const t = tableOf(map.get()) orelse return out.get();
    const mask = t.cap - 1;
    var i = WeakMapTable.probeStart(hash, mask);
    var d: u32 = 0;
    while (true) {
        const e = &t.entries()[i];
        if (e.meta & WeakMapTable.Entry.occupied == 0) break;
        if (e.isLive() and e.meta & WeakMapTable.Entry.hash_mask == hash & WeakMapTable.Entry.hash_mask) {
            out.ptr().pushPresized(rt.heap, e.key);
            out.ptr().pushPresized(rt.heap, e.value);
        }
        d += 1;
        i = (i + d) & mask;
    }
    return out.get();
}

/// `Primitive.rb_wkmap_store(map, hash, key, value)`: `key` is the stored key when
/// Ruby found an `eql?` one, so its entry is the one updated.
pub fn primKeyStore(rt: *Runtime, map_arg: Value, h: Value, key_arg: Value, value_arg: Value) Error!Value {
    if (map_arg.isFrozen()) return rt.raiseFrozen(map_arg);
    const hash = try keyMapHash(rt, h);
    const scope = rt.newScope();
    defer scope.release();
    const map = scope.holdRef(map_arg);
    const key = scope.holdRef(key_arg);
    const value = scope.holdRef(value_arg);
    return asetHashed(rt, &map, &key, &value, hash);
}

/// `Primitive.rb_wkmap_delete(map, hash, key)` -> the value, with `key` the stored key.
pub fn primKeyDelete(rt: *Runtime, map: Value, h: Value, key: Value) Error!Value {
    return deleteHashed(rt, map, key, try keyMapHash(rt, h));
}

/// `Primitive.rb_wkmap_clear(map)`
pub fn primKeyClear(rt: *Runtime, map: Value) Error!Value {
    if (map.isFrozen()) return rt.raiseFrozen(map);
    if (map.isHeapObject() and map.header().bits.layout == .weak_map) map.cast(RWeakMap).table = Value.qnil;
    return Value.qnil;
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

test "a WeakKeyMap keeps a value alive while its key lives, and drops the entry when the key dies" {
    // The second store reuses the registers of the first, which would keep its key alive.
    try expectEval(
        \\m = ObjectSpace::WeakKeyMap.new
        \\k = Object.new
        \\1.times { m[Object.new] = "dies with its key" }
        \\m[k] = "only the map holds this value"
        \\3.times { GC.start }
        \\[m.inspect[/size=\d+/], m[k], m.key?(k)].inspect
    , "[\"size=1\", \"only the map holds this value\", true]");
}

test "WeakKeyMap keys compare by eql? through collections that move them" {
    try expectEval(
        \\m = ObjectSpace::WeakKeyMap.new
        \\keys = (0...200).map { |i| "key#{i}" }
        \\keys.each_with_index { |k, i| m[k] = i }
        \\3.times { GC.start }
        \\[keys.each_with_index.all? { |k, i| m["key#{i}"] == i && m.getkey("key#{i}").equal?(k) }, m["nope"]].inspect
    , "[true, nil]");
}
