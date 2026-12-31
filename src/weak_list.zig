const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Runtime = @import("runtime.zig").Runtime;

pub const WeakList = struct {
    header: ObjectHeader,
    len: u32,
    cap: u32,
    // `cap` slots follow the header.

    const min_cap = 4;

    pub fn init(rt: *Runtime, cap: u32) !Value {
        const words = try rt.heap.allocCell(cellSize(cap));
        const list: *WeakList = @ptrCast(words.ptr);
        list.* = .{
            .header = .{ .bits = .{ .layout = .weak_list } },
            .len = 0,
            .cap = cap,
        };
        @memset(list.allSlots(), Value.qnil);
        return Value.fromHeapPtr(list);
    }

    pub fn initDefault(rt: *Runtime) !Value {
        return init(rt, min_cap);
    }

    pub fn cellSize(cap: u32) usize {
        return @sizeOf(WeakList) + cap * @sizeOf(Value);
    }

    fn allSlots(self: *WeakList) []Value {
        const bytes: [*]u8 = @ptrCast(self);
        const base: [*]Value = @ptrCast(@alignCast(bytes + @sizeOf(WeakList)));
        return base[0..self.cap];
    }

    /// The entries, nil where one has died. Safe to read while one writer appends.
    pub fn slots(self: *WeakList) []Value {
        return self.allSlots()[0..@atomicLoad(u32, &self.len, .acquire)];
    }

    /// Add `v`. Compacts into a fresh cell when full, keeping `cap` when over half
    /// the entries have died so append stays amortized O(1) without growing unboundedly.
    pub fn append(rt: *Runtime, list: Value, v: Value) !Value {
        std.debug.assert(v.isHeapObject());
        const self = list.cast(WeakList);
        if (self.len < self.cap) {
            rt.heap.writeRef(list, &self.allSlots()[self.len], v);
            @atomicStore(u32, &self.len, self.len + 1, .release);
            return list;
        }

        const scope = rt.newScope();
        defer scope.release();
        const old = scope.holdRef(list);
        const item = scope.holdRef(v);
        var live: u32 = 0;
        for (self.slots()) |slot| {
            if (slot.isHeapObject()) live += 1;
        }
        const new_cap = if (live * 2 < self.cap) self.cap else self.cap * 2;
        const grown = try init(rt, new_cap);
        // Nothing allocates from here on. The new cell is young, so its stores need
        // no barrier.
        const from = old.get().cast(WeakList);
        const to = grown.cast(WeakList);
        for (from.slots()) |slot| {
            if (!slot.isHeapObject()) continue;
            to.allSlots()[to.len] = slot;
            to.len += 1;
        }
        to.allSlots()[to.len] = item.get();
        to.len += 1;
        return grown;
    }

    /// Append `v` at `len` without reusing or compacting nil slots, keeping
    /// indices aligned with a parallel array.
    pub fn push(rt: *Runtime, list: Value, v: Value) !Value {
        std.debug.assert(v.isHeapObject());
        const self = list.cast(WeakList);
        if (self.len < self.cap) {
            rt.heap.writeRef(list, &self.allSlots()[self.len], v);
            self.len += 1;
            return list;
        }

        const scope = rt.newScope();
        defer scope.release();
        const old = scope.holdRef(list);
        const item = scope.holdRef(v);
        const grown = try init(rt, self.cap * 2);
        const from = old.get().cast(WeakList);
        const to = grown.cast(WeakList);
        @memcpy(to.allSlots()[0..from.len], from.slots());
        to.allSlots()[from.len] = item.get();
        to.len = from.len + 1;
        return grown;
    }

    /// Overwrite an existing slot with a heap value, maintaining the write barrier.
    pub fn setSlot(self: *WeakList, rt: *Runtime, idx: usize, v: Value) void {
        std.debug.assert(v.isHeapObject());
        rt.heap.writeRef(Value.fromHeapPtr(self), &self.slots()[idx], v);
    }

    /// Clear an existing slot to `nil`.
    pub fn clearSlot(self: *WeakList, idx: usize) void {
        self.slots()[idx] = Value.qnil;
    }

    /// Undo the most recent `push` (e.g. on `errdefer` when a parallel array fails to grow).
    pub fn pop(self: *WeakList) void {
        std.debug.assert(self.len > 0);
        self.len -= 1;
        self.allSlots()[self.len] = Value.qnil;
    }

    pub fn forEachWeakRef(self: *WeakList, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *Value) void) void {
        for (self.slots()) |*slot| {
            if (slot.isHeapObject()) visit(ctx, slot);
        }
    }
};

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;

test "a weak entry follows its object while something holds it, and reads nil once it dies" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    const scope = proc.newScope();
    defer scope.release();
    const list = scope.holdRef(try WeakList.initDefault(rt));
    const held = scope.holdRef(try RString.init(rt, "held", Value.absent));
    const dropped = try RString.init(rt, "dropped", Value.absent);
    list.set(try WeakList.append(rt, list.get(), held.get()));
    list.set(try WeakList.append(rt, list.get(), dropped));

    rt.collectNow();

    const entries = list.get().cast(WeakList).slots();
    try testing.expectEqual(2, entries.len);
    // Compared against the handle, which a moving collector repoints too.
    try testing.expectEqual(held.get(), entries[0]);
    try testing.expectEqualStrings("held", entries[0].cast(RString).slice());
    try testing.expectEqual(Value.qnil, entries[1]);
}

test "a weak list grows past its capacity, and reuses a dead entry's slot" {
    const proc = try Process.init(testing.allocator);
    defer proc.deinit(testing.allocator);
    const rt = proc.runtime();

    const scope = proc.newScope();
    defer scope.release();
    const list = scope.holdRef(try WeakList.init(rt, 2));
    const strong = scope.holdRef(try RArray.init(rt, 0, Value.absent));
    for (0..5) |_| {
        const inner = proc.newScope();
        defer inner.release();
        const s = inner.holdRef(try RString.init(rt, "entry", Value.absent));
        try strong.get().cast(RArray).push(rt, s.get());
        list.set(try WeakList.append(rt, list.get(), s.get()));
    }
    try testing.expectEqual(5, list.get().cast(WeakList).slots().len);
    try testing.expect(list.get().cast(WeakList).cap >= 5);

    // Only the last two stay reachable.
    const keep_a = scope.holdRef(strong.get().cast(RArray).slice()[3]);
    const keep_b = scope.holdRef(strong.get().cast(RArray).slice()[4]);
    strong.set(try RArray.init(rt, 0, Value.absent));
    rt.collectNow();

    var live: usize = 0;
    for (list.get().cast(WeakList).slots()) |e| {
        if (!e.isHeapObject()) continue;
        try testing.expect(e == keep_a.get() or e == keep_b.get());
        live += 1;
    }
    try testing.expectEqual(2, live);

    // Appending until full compacts dead slots without growing capacity.
    const cap_before = list.get().cast(WeakList).cap;
    for (0..cap_before) |_| {
        const fresh = try RString.init(rt, "fresh", Value.absent);
        list.set(try WeakList.append(rt, list.get(), fresh));
        rt.collectNow();
    }
    try testing.expectEqual(cap_before, list.get().cast(WeakList).cap);
    try testing.expect(list.get().cast(WeakList).slots().len <= cap_before);
}
