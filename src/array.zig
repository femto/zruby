//! `RArray` header and cell layout.
//!
//! `header.bits` (`ObjectHeader.Bits`, 64-bit word 0):
//!
//!   63      56 55 54 53 52 51 50            32 31            16 15       8 7        0
//!  +----------+-----+--+--+--+----------------+----------------+----------+----------+
//!  | capacity | lay |O |C |F |  shape.id (19) |  payload (16)  |  flags   |  layout  |
//!  +----------+-----+--+--+--+----------------+----------------+----------+----------+
//!  \_______________ shape (32) _______________/   ElementKind   (see below)   .array
//!
//!   O = has_object_id   C = complex   F = frozen   lay = FieldLayout (2b)
//!
//! `flags` byte (bits 15..8 of `header.bits`, atomic):
//!
//!    7     6      5      4      3      2      1      0
//!  +---+------+------+------+------+------+------+------+
//!  | 0 | shrd | xact | fin  | fstr | shr  | hfld | hadr |
//!  +---+------+------+------+------+------+------+------+
//!         |      |      |      |      |      |      +-- hash_from_address
//!         |      |      |      |      |      +-- has_hash_field
//!         |      |      |      |      +-- shareable_flag
//!         |      |      |      +-- fstring_flag (unused on Array)
//!         |      |      +-- has_finalizer_flag
//!         |      +-- exact_builtin_flag
//!         +-- shared_buffer_flag (CoW: another Array may share `buf`)
//!
//! `RArray` (40 bytes) and `ArrayBuffer` (32 + `cap` * 8 bytes):
//!
//!   RArray                                  ArrayBuffer (pointed to by `buf`)
//!    0 +---------------------------------+    0 +-----------------------------+
//!      | header.bits (64b)               |      | header.bits (.array_buffer) |
//!    8 +---------------------------------+    8 +-----------------------------+
//!      | header.class (Value)            |      | header.class (absent)       |
//!   16 +---------------------------------+   16 +-----------------------------+
//!      | fields (Value)                  |      | len (usize, GC-traced)      |
//!   24 +---------------------------------+   24 +-----------------------------+
//!      | buf (Value)                     |      | cap (usize)                 |
//!   32 +----------------+----------------+   32 +-----------------------------+
//!      |  start (u32)   |  count (u32)   |      | items[0..cap] (Value)       |
//!   40 +----------------+----------------+      +-----------------------------+

const std = @import("std");
const Value = @import("value.zig").Value;
const RNumeric = @import("numeric.zig").RNumeric;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const ElementKind = object.ElementKind;
const Gc = @import("gc.zig").Gc;
const Heap = @import("heap.zig").Heap;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RRange = @import("range.zig").RRange;
const shape = @import("shape.zig");
const handle = @import("handle.zig");

pub const RArray = struct {
    header: ObjectHeader,
    /// The first ivar, or an `RFields` once there are more.
    fields: Value = Value.qundef,
    /// Heap reference to this array's `ArrayBuffer`.
    buf: Value,
    /// The elements are `buf`'s slots `start..start + count`. While `isShared`, other
    /// Arrays may be using the same `buf`, so nothing writes to it: see `unshare`.
    start: u32 = 0,
    count: u32 = 0,

    const initial_cap: usize = 4;

    const Self = @This();

    /// `Array.allocate`: an empty array belonging to the class it was handed.
    fn arrayAlloc(rt: *Runtime, class: Value) Error!Value {
        return RArray.init(rt, initial_cap, class);
    }

    /// `Array#length`
    pub fn arrayLength(_: *Runtime, recv: Value) Error!Value {
        return Value.fromInt(@intCast(recv.cast(Self).len()));
    }

    /// `Array#[]`
    pub fn arrayAref(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        switch (args.len) {
            1 => return arrayGet(rt, recv, args[0]),
            2 => {
                const scope = rt.newScope();
                defer scope.release();
                const ary = scope.holdRef(recv);
                const len_arg = scope.holdRef(args[1]);
                const start = try indexArg(rt, args[0]);
                const count = try indexArg(rt, len_arg.get());
                return subseq(rt, ary.get(), start, count);
            },
            else => return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 1..2)", .{args.len}),
        }
    }

    pub fn arrayGet(rt: *Runtime, recv: Value, index: Value) Error!Value {
        if (index.isLayout(.range)) return sliceRange(rt, recv, index);
        if (index.isHeapObject() and index.header().bits.layout == .object) {
            if (isArithmeticSequence(rt, index)) {
                const scope = rt.newScope();
                defer scope.release();
                const ary = scope.holdRef(recv);
                const idx_h = scope.holdRef(index);
                const id = try rt.intern("__slice_aseq__");
                return rt.dispatch(id, ary.get(), &.{idx_h.get()});
            }
        }
        const scope = rt.newScope();
        defer scope.release();
        const ary = scope.hold(Self, recv);
        const idx = try indexArg(rt, index);
        return ary.ptr().get(idx);
    }

    fn isArithmeticSequence(rt: *Runtime, v: Value) bool {
        const enum_id = rt.shared.symbols.lookup("Enumerator") orelse return false;
        const c_enum = rt.constGet(enum_id) orelse return false;
        const aseq_id = rt.shared.symbols.lookup("ArithmeticSequence") orelse return false;
        const c_aseq = c_enum.cast(RClass).constGet(aseq_id) orelse return false;
        var cur: ?Value = rt.realClassOf(v);
        while (cur) |cls| {
            if (cls.raw() == c_aseq.raw()) return true;
            const sup = cls.cast(RClass).super;
            cur = if (sup.isNil() or sup.isAbsent()) null else sup;
        }
        return false;
    }

    /// `a[b..e]`: a new Array of the elements the range covers, or nil when it starts
    /// past the end. A nil bound is open — `a[1..]` runs to the end, `a[..2]` from 0.
    fn sliceRange(rt: *Runtime, recv: Value, range: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const ary = scope.holdRef(recv);
        const n: i64 = @intCast(recv.cast(Self).len());
        const bl = try RRange.begLen(rt, range, n) orelse return Value.qnil;
        return run(rt, ary.get(), @intCast(bl.beg), @intCast(bl.len), rt.cArray);
    }

    fn subseq(rt: *Runtime, recv: Value, start: i64, want: i64) Error!Value {
        const n: i64 = @intCast(recv.cast(Self).len());
        const first = if (start < 0) start + n else start;
        if (first < 0 or first > n or want < 0) return Value.qnil;
        return run(rt, recv, @intCast(first), @intCast(@min(want, n - first)), rt.cArray);
    }

    /// Shorter runs are copied: that's about as cheap, and leaves both arrays writable.
    const share_min: usize = 64;

    /// `count` of `recv`'s elements from `first` on, as a new Array of `class`.
    fn run(rt: *Runtime, recv: Value, first: usize, count: usize, class: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const src = scope.hold(Self, recv);
        // Not a small part of a big buffer, which it would keep alive. Doubling leaves up
        // to half of `cap` spare, so that gets the looser limit.
        const shared_buf = src.ptr().buffer();
        if (count >= share_min and count >= @max(shared_buf.len / 2, shared_buf.cap / 4)) {
            const cls = scope.holdRef(class);
            const buf = scope.holdRef(src.ptr().buf);
            const out = try initCell(rt, cls, buf);
            const arr = out.cast(Self);
            arr.start = @intCast(src.ptr().start + first);
            arr.count = @intCast(count);
            arr.noteKind(src.ptr().elementKind());
            object.setSharedBuffer(out, true);
            // A frozen source is never written, and another Ractor may be reading it.
            if (!src.get().isFrozen()) object.setSharedBuffer(src.get(), true);
            return out;
        }
        // Presized, so the copy below cannot allocate and move `src`.
        const out = scope.hold(Self, try RArray.init(rt, count, class));
        var i: usize = 0;
        while (i < count) : (i += 1) {
            out.ptr().pushPresized(rt.heap, src.ptr().at(first + i));
        }
        return out.get();
    }

    fn indexArg(rt: *Runtime, v: Value) Error!i64 {
        return RNumeric.toLong(rt, v);
    }

    /// `Array#<<`, and `Primitive.rb_builtin_ary_push(ary, v)` — the compiler emits
    /// the primitive to fold trailing args onto a splat Array (`foo(1, *a, 2)`). Both
    /// reach this same body, but only the method reaches it through dispatch, so a
    /// monkeypatched `<<` cannot change what a splat call appends with.
    pub fn arrayPush(rt: *Runtime, recv: Value, v: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        const scope = rt.newScope();
        defer scope.release();
        const held = scope.holdRef(recv);
        try held.get().cast(Self).push(rt, v);
        return held.get();
    }

    /// `Array#dup`: a shallow, mutable copy.
    fn arrayDup(rt: *Runtime, recv: Value) Error!Value {
        return RArray.dup(rt, recv);
    }

    /// `Array#pop`: remove and return the last element, or nil when empty.
    fn arrayPop(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        if (args.len == 0) return recv.cast(Self).pop();

        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        const n = try @import("numeric.zig").RNumeric.toLong(rt, args[0]);
        if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative array size");
        if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());

        const cur_len = arr.ptr().len();
        const count: usize = @min(@as(usize, @intCast(n)), cur_len);
        const out = scope.hold(Self, try RArray.init(rt, count, rt.cArray));
        const start = arr.ptr().len() - count;
        for (0..count) |i| {
            try out.ptr().push(rt, arr.ptr().at(start + i));
        }
        arr.ptr().truncate(start);
        return out.get();
    }

    pub fn pop(self: *RArray) Value {
        const n = self.len();
        if (n == 0) return Value.qnil;
        const last = self.at(n - 1);
        self.setLen(n - 1);
        return last;
    }

    /// Remove and return the element at `idx` (in bounds), shifting the rest down.
    pub fn deleteAt(self: *RArray, rt: *Runtime, idx: usize) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, Value.fromHeapPtr(self));
        try arr.ptr().unshare(rt);
        const live = arr.ptr().mutSlice();
        const v = live[idx];
        moveSlots(rt.heap, live[idx .. live.len - 1], live[idx + 1 ..]);
        arr.ptr().truncate(live.len - 1);
        return v;
    }

    /// Empty the array, keeping its capacity.
    pub fn clear(self: *RArray) void {
        self.truncate(0);
    }

    const max_capa: usize = 1 << 30;
    /// What `start` and `count` can index.
    const max_len: usize = std.math.maxInt(u32);

    /// `Primitive.rb_ary_new_capa(cap)`: an empty `Array` whose buffer already
    /// has room for `cap` elements.
    pub fn builtinAryNewCapa(rt: *Runtime, cap_v: Value) Error!Value {
        const cap = try RNumeric.toLong(rt, cap_v);
        if (cap < 0) return rt.raiseWith(rt.eArgumentError, "negative array size");
        if (cap > max_capa) return rt.raiseWith(rt.eArgumentError, "array size too big");
        return RArray.init(rt, @intCast(cap), rt.cArray);
    }

    pub fn builtinArySetLen(rt: *Runtime, recv: Value, len_arg: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        const keep: usize = @intCast(len_arg.toInt());
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        arr.ptr().truncate(keep);
        // Let go of the elements rather than keep the shared buffer for its room.
        if (keep == 0) try arr.ptr().unshare(rt);
        return arr.get();
    }

    pub fn builtinAryAppendSlice(rt: *Runtime, dst_v: Value, src_v: Value, start_v: Value, len_v: Value) Error!Value {
        if (dst_v.isFrozen()) return rt.raiseFrozen(dst_v);
        const start: usize = @intCast(start_v.toInt());
        const count: usize = @intCast(len_v.toInt());
        if (count == 0) return dst_v;

        const scope = rt.newScope();
        defer scope.release();
        const dst = scope.hold(Self, dst_v);
        const src = scope.hold(Self, src_v);

        if (dst.ptr().header.shape().id != .root) {
            var i: usize = 0;
            while (i < count) : (i += 1) {
                try dst.ptr().checkElement(rt, src.ptr().at(start + i));
            }
        }

        const old_len = dst.ptr().len();
        try dst.ptr().ensureCapacity(rt, old_len + count);

        const dst_buf_val = dst.ptr().buf;
        const dst_slots = dst.ptr().slots()[old_len..][0..count];
        const src_slots = src.ptr().slice()[start..][0..count];
        for (dst_slots, src_slots) |*slot, val| {
            rt.heap.writeRef(dst_buf_val, slot, val);
        }
        dst.ptr().noteKind(src.ptr().elementKind());
        dst.ptr().setLen(old_len + count);
        return dst.get();
    }

    pub fn builtinAryRotateBang(rt: *Runtime, recv: Value, count_v: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        const n = recv.cast(Self).len();
        if (n <= 1) return recv;
        const count = count_v.toInt();
        const start: usize = @intCast(@mod(count, @as(i64, @intCast(n))));
        if (start == 0) return recv;

        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        try arr.ptr().unshare(rt);
        const elems = arr.ptr().mutSlice();
        std.mem.rotate(Value, elems, start);
        rt.heap.movedWithin(elems);
        return arr.get();
    }

    pub noinline fn arrayPlusFast(rt: *Runtime, lhs_v: Value, rhs_v: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const lhs = scope.hold(Self, lhs_v);
        const rhs = scope.hold(Self, rhs_v);
        const a_len = lhs.ptr().len();
        const b_len = rhs.ptr().len();
        if (a_len > max_capa or b_len > max_capa - a_len) {
            return rt.raiseWith(rt.eArgumentError, "array size too big");
        }
        const total = a_len + b_len;
        const out_v = try RArray.init(rt, total, rt.cArray);
        if (total == 0) return out_v;
        const out = out_v.cast(Self);
        const dst_buf_val = out.buf;
        const dst_slots = out.slots()[0..total];
        const a_slots = lhs.ptr().slice();
        const b_slots = rhs.ptr().slice();
        for (dst_slots[0..a_len], a_slots) |*slot, val| {
            rt.heap.writeRef(dst_buf_val, slot, val);
        }
        for (dst_slots[a_len..total], b_slots) |*slot, val| {
            rt.heap.writeRef(dst_buf_val, slot, val);
        }
        out.noteKind(lhs.ptr().elementKind().join(rhs.ptr().elementKind()));
        out.setLen(total);
        return out_v;
    }

    /// `Array#shift`: remove and return the first element, or nil when empty. The
    /// frozen check comes before the empty one, so `[].freeze.shift` raises rather
    /// than answering nil — CRuby's `rb_ary_shift` checks in that order too.
    fn arrayShift(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (args.len > 1) return rt.raisef(rt.eArgumentError, "wrong number of arguments (given {d}, expected 0..1)", .{args.len});
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        if (args.len == 0) {
            const arr = recv.cast(Self);
            if (arr.len() == 0) return Value.qnil;
            const front = arr.at(0);
            arr.behead(rt.heap, 1);
            return front;
        }

        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        const n = try @import("numeric.zig").RNumeric.toLong(rt, args[0]);
        if (n < 0) return rt.raiseWith(rt.eArgumentError, "negative array size");
        if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());

        const cur_len = arr.ptr().len();
        const count: usize = @min(@as(usize, @intCast(n)), cur_len);
        const out = scope.hold(Self, try RArray.init(rt, count, rt.cArray));
        for (0..count) |i| {
            try out.ptr().push(rt, arr.ptr().at(i));
        }
        arr.ptr().behead(rt.heap, count);
        return out.get();
    }

    fn arrayUnshift(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        if (args.len == 0) return recv;

        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, recv);

        for (args) |v| try arr.ptr().checkElement(rt, v);
        try arr.ptr().ensureFrontRoom(rt, args.len);
        // `args` names GC-scanned slots, so making room may have moved what it points
        // to but not lost it. Read the args now.
        arr.ptr().prepend(rt.heap, args);
        return arr.get();
    }

    /// `Array#[]=` (2-arg fast path, also called directly by VM)
    pub fn arraySet(rt: *Runtime, recv: Value, index: Value, v: Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        return recv.cast(Self).put(rt, index, v);
    }

    fn arrayAset(rt: *Runtime, recv: Value, args: []const Value) Error!Value {
        if (recv.isFrozen()) return rt.raiseFrozen(recv);
        return switch (args.len) {
            2 => recv.cast(Self).put(rt, args[0], args[1]),
            3 => recv.cast(Self).putSlice(rt, args[0], args[1], args[2]),
            else => rt.raiseArityRange(args.len, 2, 3),
        };
    }

    /// `Array#delete`
    fn arrayDelete(rt: *Runtime, recv: Value, item: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        const target = scope.holdRef(item);
        const blk = scope.holdRef(rt.vm.ec.passed_block);
        const last = scope.holdRef(Value.qnil);
        const elem = scope.holdRef(Value.qnil);
        var found = false;

        var src: usize = 0;
        var dst: usize = 0;
        while (src < arr.ptr().len()) : (src += 1) {
            elem.set(arr.ptr().at(src));
            if (try rt.equal(elem.get(), target.get())) {
                // Checked here, not up front: a miss on a frozen array is legal.
                if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());
                last.set(elem.get());
                found = true;
                continue;
            }
            if (dst != src) {
                // `==` can run Ruby that freezes, shares or shrinks the array.
                if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());
                try arr.ptr().ensureCapacity(rt, dst + 1);
                arr.ptr().putPresized(rt.heap, dst, elem.get());
            }
            dst += 1;
        }

        if (!found) {
            if (!blk.get().isNil()) return rt.vm.callBlock(blk.get(), &.{});
            return Value.qnil;
        }
        if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());
        if (dst < arr.ptr().len()) arr.ptr().truncate(dst);
        return last.get();
    }

    /// `Array#include?`
    fn arrayIncludes(rt: *Runtime, recv: Value, item: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(Self, recv);
        const target = scope.holdRef(item);
        const elem = scope.holdRef(Value.qnil);

        var i: usize = 0;
        while (i < arr.ptr().len()) : (i += 1) {
            elem.set(arr.ptr().at(i));
            if (try rt.equal(elem.get(), target.get())) return Value.qtrue;
        }
        return Value.qfalse;
    }

    pub fn arrayConcat(rt: *Runtime, dst: Value, src: Value) Error!Value {
        return fcoreAryConcat(rt, dst, dst, src);
    }

    /// The append step of an array literal with a splat in it (`[a, *b]`): every
    /// element of `src` onto the end of `dst`.
    ///
    /// Lives on `RubyVM::FrozenCore` rather than as `Array#concat` so what an array
    /// literal means cannot change under a program that redefines a method.
    pub fn fcoreAryConcat(rt: *Runtime, _: Value, dst: Value, src: Value) Error!Value {
        // Only the compiler emits this, with an array it built and a coerced splat.
        std.debug.assert(dst.isLayout(.array) and src.isLayout(.array));
        if (dst.isFrozen()) return rt.raiseFrozen(dst);

        const scope = rt.newScope();
        defer scope.release();
        const d = scope.hold(Self, dst);
        const s = scope.hold(Self, src);

        // Grow once, then append without allocating: a per-element `push` could move
        // `src`'s buffer out from under the walk.
        const extra = s.ptr().len();
        try d.ptr().ensureCapacity(rt, d.ptr().len() + extra);
        var i: usize = 0;
        while (i < extra) : (i += 1) {
            const v = s.ptr().at(i);
            try d.ptr().checkElement(rt, v);
            d.ptr().pushPresized(rt.heap, v);
        }
        return d.get();
    }

    /// The middle of a multiple assignment with a splat target (`a, *b, c = x`), as
    /// a new Array: `pre` targets take from the front, `post` from the back, and this
    /// is what lies between them — empty when the two sections meet or overlap.
    pub fn fcoreAryRest(rt: *Runtime, _: Value, arr: Value, pre: Value, post: Value) Error!Value {
        if (!arr.isLayout(.array) or !pre.isFixnum() or !post.isFixnum()) return error.NotImplemented;
        const lo: usize = @intCast(pre.toInt());
        const n_post: usize = @intCast(post.toInt());

        const scope = rt.newScope();
        defer scope.release();
        const a = scope.hold(Self, arr);

        const hi = a.ptr().len() -| n_post;
        const count = hi -| lo;
        return run(rt, a.get(), if (count == 0) 0 else lo, count, rt.cArray);
    }

    /// The tail of the same assignment: exactly `post` elements, starting where the
    /// front section ends. Short of that many, the rest come out nil — `a, *b, c = [1]`
    /// leaves `c` nil rather than handing it the element `a` already took.
    pub fn fcoreAryPost(rt: *Runtime, _: Value, arr: Value, pre: Value, post: Value) Error!Value {
        if (!arr.isLayout(.array) or !pre.isFixnum() or !post.isFixnum()) return error.NotImplemented;
        const lo: usize = @intCast(pre.toInt());
        const n_post: usize = @intCast(post.toInt());

        const scope = rt.newScope();
        defer scope.release();
        const a = scope.hold(Self, arr);

        const start = @max(a.ptr().len() -| n_post, lo);
        const out = scope.hold(Self, try Self.init(rt, n_post, rt.cArray));
        var i: usize = 0;
        while (i < n_post) : (i += 1) {
            // `get` answers nil past the end, which is the padding this needs.
            out.ptr().pushPresized(rt.heap, try a.ptr().get(@intCast(start + i)));
        }
        return out.get();
    }

    /// The same step for a single element (`[*a, b]`). Past a splat the compiler no
    /// longer knows an element's index, so it appends rather than storing.
    pub fn fcoreAryPush(rt: *Runtime, _: Value, dst: Value, v: Value) Error!Value {
        if (!dst.isLayout(.array)) return error.NotImplemented;
        return arrayPush(rt, dst, v);
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.defineAllocFunc(rt.cArray, arrayAlloc);
        try rt.defineFrozenMethod(rt.cArray, "length", arrayLength);
        try rt.defineFrozenMethod(rt.cArray, "[]", arrayAref);
        try rt.defineFrozenMethod(rt.cArray, "[]=", arrayAset);
        try rt.defineFrozenMethod(rt.cArray, "<<", arrayPush);
        try rt.defineFrozenMethod(rt.cArray, "dup", arrayDup);
        try rt.defineFrozenMethod(rt.cArray, "pop", arrayPop);
        try rt.defineFrozenMethod(rt.cArray, "shift", arrayShift);
        try rt.defineFrozenMethod(rt.cArray, "unshift", arrayUnshift);
        try rt.defineFrozenMethod(rt.cArray, "delete", arrayDelete);
        try rt.defineFrozenMethod(rt.cArray, "include?", arrayIncludes);
    }

    pub fn init(rt: *Runtime, cap: usize, class: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);

        if (cap > max_len) return rt.raiseWith(rt.eArgumentError, "array size too big");
        const buf_ref = scope.holdRef(try ArrayBuffer.init(rt, cap));
        return initCell(rt, cls, buf_ref);
    }

    fn initCell(rt: *Runtime, cls: handle.Ref, buf_ref: handle.Ref) !Value {
        const arr_words = try rt.heap.allocCell(@sizeOf(RArray));
        const arr: *RArray = @ptrCast(arr_words.ptr);
        const flags: u8 = if (!rt.relaxed and cls.get() == rt.cArray) object.exact_builtin_flag else 0;
        arr.header = .{ .bits = .{ .layout = .array, .flags = flags }, .class = cls.get() };
        arr.fields = Value.qundef;
        arr.start = 0;
        arr.count = 0;
        rt.heap.writeRef(Value.fromHeapPtr(arr), &arr.buf, buf_ref.get());
        return Value.fromHeapPtr(arr);
    }

    /// A copy of `src`'s class, bound with the type arguments `src` is.
    pub fn dup(rt: *Runtime, src: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const from = scope.holdRef(src);
        const out = try copyAs(rt, src, rt.realClassOf(src));
        out.cast(Self).inheritBoundType(rt, from.get().cast(Self));
        return out;
    }

    /// `src`'s elements in a new Array, which is what a splat makes of one.
    pub fn toPlain(rt: *Runtime, src: Value) !Value {
        return copyAs(rt, src, rt.cArray);
    }

    fn copyAs(rt: *Runtime, src: Value, class: Value) !Value {
        return run(rt, src, 0, src.cast(Self).len(), class);
    }

    fn buffer(self: *const RArray) *ArrayBuffer {
        return @ptrCast(@alignCast(self.buf.asHeapPtr()));
    }

    /// The buffer from the first element on, with whatever spare room follows the last.
    inline fn slots(self: *RArray) []Value {
        std.debug.assert(!self.isShared());
        const buf = self.buffer();
        return buf.items()[self.start..buf.cap];
    }

    pub fn slice(self: *const RArray) []const Value {
        return self.buffer().items()[self.start..][0..self.count];
    }

    /// `slice` for a caller that writes to it, and has called `unshare` or built the array.
    pub fn mutSlice(self: *RArray) []Value {
        std.debug.assert(!self.isShared());
        return self.buffer().items()[self.start..][0..self.count];
    }

    inline fn isShared(self: *const RArray) bool {
        return object.hasSharedBuffer(&self.header);
    }

    /// Give this array a buffer of its own to write to, if it doesn't have one.
    inline fn unshare(self: *RArray, rt: *Runtime) !void {
        if (self.isShared()) try self.reallocBuffer(rt, self.count, 0);
    }

    /// Move elements within one buffer. Creates no new reference, so no write barrier.
    fn moveSlots(heap: *Heap, dst: []Value, src: []const Value) void {
        @memmove(dst, src);
        heap.movedWithin(dst);
    }

    /// The element at `idx`, which is in bounds.
    pub inline fn at(self: *const RArray, idx: usize) Value {
        std.debug.assert(idx < self.count);
        return self.buffer().items()[self.start + idx];
    }

    pub inline fn elementKind(self: *const RArray) ElementKind {
        return self.header.bits.payload.array.elements;
    }

    inline fn setKind(self: *RArray, kind: ElementKind) void {
        if (kind != self.elementKind()) object.elementKindByte(&self.header).* = kind;
    }

    /// Every write of an element has to go through this or `noteKind`.
    inline fn noteElement(self: *RArray, v: Value) void {
        if (!self.elementKind().holds(v)) self.setKind(self.elementKind().widened(v));
    }

    inline fn noteKind(self: *RArray, kind: ElementKind) void {
        self.setKind(self.elementKind().join(kind));
    }

    /// Every slot before the new end must be initialized: the collector traces them.
    inline fn setLen(self: *RArray, n: usize) void {
        self.count = @intCast(n);
        if (n == 0) self.setKind(.empty);
        if (!self.isShared()) self.buffer().len = self.start + n;
    }

    fn truncate(self: *RArray, new_len: usize) void {
        if (!self.isShared()) @memset(self.mutSlice()[new_len..], Value.qnil);
        self.setLen(new_len);
    }

    const behead_move_max: usize = 16;

    fn behead(self: *RArray, heap: *Heap, n: usize) void {
        const survivors = self.len() - n;
        if (self.isShared()) {
            self.start += @intCast(n);
            self.setLen(survivors);
            return;
        }
        const live = self.mutSlice();
        if (live.len < behead_move_max) {
            moveSlots(heap, live[0..survivors], live[n..]);
        } else {
            // Still traced, so they can't keep what they held.
            // A `shift` of one skips the `memset` call.
            if (n == 1) live[0] = Value.qnil else @memset(live[0..n], Value.qnil);
            self.start += @intCast(n);
        }
        self.setLen(survivors);
    }

    /// Move the elements so they begin at slot `new_start`, freeing the space on the
    /// side they moved away from.
    fn slideTo(self: *RArray, heap: *Heap, new_start: usize) void {
        const old_start = self.start;
        if (new_start == old_start) return;
        const n = self.len();
        const all = self.buffer().items()[0..self.buffer().cap];
        moveSlots(heap, all[new_start..][0..n], all[old_start..][0..n]);
        if (new_start > old_start) @memset(all[old_start..new_start], Value.qnil);
        self.start = @intCast(new_start);
        self.setLen(n);
    }

    /// Write `vals` in front of the first element. `ensureFrontRoom` is the caller's job.
    fn prepend(self: *RArray, heap: *Heap, vals: []const Value) void {
        const n = self.len();
        self.start -= @intCast(vals.len);
        for (self.slots()[0..vals.len], vals) |*slot, v| {
            heap.writeRef(self.buf, slot, v);
            self.noteElement(v);
        }
        self.setLen(n + vals.len);
    }

    /// A fatal `TypeError` when `v` isn't of the type this Array is bound with.
    /// Allocates only to raise.
    inline fn checkElement(self: *const RArray, rt: *Runtime, v: Value) Error!void {
        if (self.takes(rt, v)) return;
        return self.checkElementTyped(rt, v);
    }

    /// Whether `v` is quickly known to fit the type this Array is bound with, if any.
    /// False only means that `checkElementTyped` has to decide.
    pub inline fn takes(self: *const RArray, rt: *const Runtime, v: Value) bool {
        const id = self.header.shape().id;
        if (id == .root or self.elementKind().provesType(v)) return true;
        const atoms = rt.shared.shapes.boundAtoms(id, 1) orelse return false;
        return object.TypeSet.atomIn(v, atoms[0]);
    }

    /// Off the root shape: bound, or unbound with ivars or declarations of its own.
    fn checkElementTyped(self: *const RArray, rt: *Runtime, v: Value) Error!void {
        var buf: [shape.max_bound_types]shape.BoundType = undefined;
        const args = rt.shared.shapes.boundTypes(self.header.shape().id, &buf) orelse return;
        if (args.len == 0 or rt.relaxed) return;
        return args[0].check(rt, v);
    }

    /// Binds this Array, fresh and of `src`'s class, with what `src` is bound with.
    fn inheritBoundType(self: *RArray, rt: *const Runtime, src: *const RArray) void {
        const node = rt.shared.shapes.at(src.header.shape().id).boundTypesNode();
        if (node == .none) return;
        self.header.setShape(self.header.shape().withId(node));
    }

    pub fn push(self: *RArray, rt: *Runtime, v: Value) !void {
        try self.checkElement(rt, v);
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(RArray, Value.fromHeapPtr(self));
        const hv = scope.holdRef(v);

        try arr.ptr().ensureCapacity(rt, arr.ptr().len() + 1);
        arr.ptr().pushPresized(rt.heap, hv.get());
    }

    /// Append without growing: the caller sized the array with `init`. Allocates
    /// nothing — unlike `push`, which may reallocate the buffer — so a walk over some
    /// other object's storage stays valid across a run of these.
    pub fn pushPresized(self: *RArray, heap: *Heap, v: Value) void {
        const pushed = self.pushInRoom(heap, v);
        std.debug.assert(pushed);
    }

    /// `pushPresized` that returns false when there is no spare slot to write to.
    pub inline fn pushInRoom(self: *RArray, heap: *Heap, v: Value) bool {
        const buf = self.buffer();
        const end = @as(usize, self.start) + self.count;
        if (end >= buf.cap or self.isShared()) return false;
        heap.writeRef(self.buf, &buf.items()[end], v);
        self.noteElement(v);
        self.count += 1;
        buf.len = end + 1;
        return true;
    }

    /// Overwrite the element at `idx`. False when there is none, or the buffer is shared.
    pub inline fn storeInPlace(self: *RArray, heap: *Heap, idx: usize, v: Value) bool {
        if (idx >= self.count or self.isShared()) return false;
        heap.writeRef(self.buf, &self.buffer().items()[self.start + idx], v);
        self.noteElement(v);
        return true;
    }

    /// Store at `idx` without growing the buffer, filling any gap past the end with nil.
    pub fn putPresized(self: *RArray, heap: *Heap, idx: usize, v: Value) void {
        const n = self.len();
        const all = self.slots();
        // nil is an immediate, so the gap needs no write barrier.
        if (idx > n) {
            @memset(all[n..idx], Value.qnil);
            self.noteElement(Value.qnil);
        }
        heap.writeRef(self.buf, &all[idx], v);
        self.noteElement(v);
        if (idx >= n) self.setLen(idx + 1);
    }

    pub inline fn len(self: *const RArray) usize {
        return self.count;
    }

    pub fn get(self: *const RArray, idx: i64) Error!Value {
        var signed = idx;

        // A negative index counts back from the end, as in Ruby.
        if (signed < 0) signed += @intCast(self.len());
        // Past either end reads nil; only a write past the front is an IndexError.
        if (signed < 0) return Value.qnil;

        const i: usize = @intCast(signed);

        if (i >= self.len()) {
            return Value.qnil;
        } else {
            return self.at(i);
        }
    }

    pub fn put(self: *RArray, rt: *Runtime, idx: Value, v: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(RArray, Value.fromHeapPtr(self));
        const hv = scope.holdRef(v);

        if (idx.isLayout(.range)) {
            const r_h = scope.holdRef(idx);
            const r0 = r_h.get().cast(RRange);
            const has_beg = !r0.begin.isNil();
            const has_end = !r0.end.isNil();
            const excl = r0.exclude_end;
            var b: i64 = if (has_beg) try indexArg(rt, r0.begin) else 0;
            var e: i64 = if (has_end) try indexArg(rt, r_h.get().cast(RRange).end) else -1;
            const cur_len: i64 = @intCast(arr.ptr().len());
            if (b < 0) b += cur_len;
            if (b < 0) return rt.raiseWith(rt.eRangeError, "range out of range");
            if (has_end) {
                if (e < 0) e += cur_len;
                if (!excl) e += 1;
            } else {
                e = cur_len;
            }
            const slice_len: i64 = if (e > b) e - b else 0;
            return arr.ptr().putSlice(rt, Value.fromInt(b), Value.fromInt(slice_len), hv.get());
        }

        const orig_signed = try indexArg(rt, idx);
        // `to_int` can freeze the array.
        if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());
        var signed = orig_signed;
        // A negative index counts back from the end, as in Ruby.
        const cur_len = arr.ptr().len();
        if (signed < 0) signed += @intCast(cur_len);
        if (signed < 0) return rt.raisef(rt.eIndexError, "index {d} too small for array; minimum: -{d}", .{ orig_signed, cur_len });

        const i: usize = @intCast(signed);
        try arr.ptr().checkElement(rt, hv.get());
        if (i > cur_len) try arr.ptr().checkElement(rt, Value.qnil);

        // Room for `i + 1` elements: index `i` needs slot `i` to exist.
        try arr.ptr().ensureCapacity(rt, i + 1);
        // Re-derive: growth (and rooting `v`) may have collected and moved cells.
        arr.ptr().putPresized(rt.heap, i, hv.get());
        return hv.get();
    }

    pub fn putSlice(self: *RArray, rt: *Runtime, start_val: Value, len_val: Value, v: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(RArray, Value.fromHeapPtr(self));
        const hv = scope.holdRef(v);

        var start = try indexArg(rt, start_val);
        const len_arg = try indexArg(rt, len_val);
        if (len_arg < 0) return rt.raisef(rt.eIndexError, "negative length ({d})", .{len_arg});

        const cur_len = arr.ptr().len();
        const orig_start = start;
        if (start < 0) start += @intCast(cur_len);
        if (start < 0) return rt.raisef(rt.eIndexError, "index {d} too small for array; minimum: -{d}", .{ orig_start, cur_len });

        const start_u: usize = @intCast(start);
        const len_u: usize = @intCast(len_arg);

        // Coerce RHS via `to_ary` if available; non-arrays (including nil) wrap as [v].
        const repl_arr = scope.holdRef(Value.qnil);
        if (hv.get().isLayout(.array)) {
            repl_arr.set(hv.get());
        } else {
            const to_ary_id = try rt.intern("to_ary");
            if (rt.findMethod(hv.get(), to_ary_id)) |found| {
                if (rt.resolveZSuper(rt.classOf(hv.get()), found) != null) {
                    const coerced = try rt.dispatch(to_ary_id, hv.get(), &.{});
                    if (!coerced.isNil()) {
                        if (!coerced.isLayout(.array)) {
                            return rt.raisef(rt.eTypeError, "can't convert {s} into Array ({s}#to_ary gives {s})", .{
                                rt.nameOfClassOf(hv.get()),
                                rt.nameOfClassOf(hv.get()),
                                rt.nameOfClassOf(coerced),
                            });
                        }
                        repl_arr.set(coerced);
                    }
                }
            }
        }

        // `to_int` and `to_ary` can freeze the array.
        if (arr.get().isFrozen()) return rt.raiseFrozen(arr.get());

        // Self-assignment (`a[1, 2] = a`) would overwrite the source slice while shifting.
        if (repl_arr.get().raw() == arr.get().raw()) {
            const copy = try RArray.dup(rt, arr.get());
            repl_arr.set(copy);
        }

        const repl_len: usize = if (repl_arr.get().isLayout(.array)) repl_arr.get().cast(RArray).len() else 1;
        const old_len = arr.ptr().len();

        if (repl_arr.get().isLayout(.array)) {
            const repl = repl_arr.get().cast(RArray);
            for (0..repl_len) |i| try arr.ptr().checkElement(rt, repl.at(i));
        } else {
            try arr.ptr().checkElement(rt, hv.get());
        }
        if (start_u > old_len) try arr.ptr().checkElement(rt, Value.qnil);

        if (start_u > old_len) {
            const new_len = start_u + repl_len;
            try arr.ptr().ensureCapacity(rt, new_len);
            @memset(arr.ptr().slots()[old_len..start_u], Value.qnil);
            arr.ptr().noteElement(Value.qnil);
            arr.ptr().writeSlice(rt.heap, start_u, repl_arr.get(), hv.get());
            arr.ptr().setLen(new_len);
        } else {
            const del_len = @min(len_u, old_len - start_u);
            const new_len = old_len - del_len + repl_len;
            if (new_len > old_len or arr.ptr().isShared()) try arr.ptr().ensureCapacity(rt, new_len);
            const all = arr.ptr().slots();
            const tail_len = old_len - (start_u + del_len);
            if (tail_len > 0 and repl_len != del_len) {
                moveSlots(rt.heap, all[start_u + repl_len ..][0..tail_len], all[start_u + del_len ..][0..tail_len]);
            }
            if (del_len == old_len) arr.ptr().setKind(.empty);
            arr.ptr().writeSlice(rt.heap, start_u, repl_arr.get(), hv.get());
            if (new_len < old_len) @memset(all[new_len..old_len], Value.qnil);
            arr.ptr().setLen(new_len);
        }

        return hv.get();
    }

    fn writeSlice(self: *RArray, heap: *Heap, first: usize, repl_arr: Value, single: Value) void {
        const dst = self.slots()[first..];
        if (repl_arr.isLayout(.array)) {
            const repl = repl_arr.cast(RArray).slice();
            for (dst[0..repl.len], repl) |*slot, elem| heap.writeRef(self.buf, slot, elem);
            self.noteKind(repl_arr.cast(RArray).elementKind());
        } else {
            heap.writeRef(self.buf, &dst[0], single);
            self.noteElement(single);
        }
    }

    /// Room for `min_cap` elements, in a buffer this array can write to.
    fn ensureCapacity(self: *RArray, rt: *Runtime, min_cap: usize) !void {
        if (self.isShared()) return self.reallocBuffer(rt, min_cap, 0);
        const buf = self.buffer();
        if (self.start + min_cap <= buf.cap) return;

        // A `behead` left a gap at the front, and sliding the live range back into it
        // makes room without allocating. This is what keeps an alternating push/shift
        // queue from doubling forever. Only worth it while it leaves headroom to push
        // into, or a full queue would slide on every push; CRuby's rule is the same
        // `capa >> 6` in `ary_ensure_room_for_push`.
        if (self.start > 0 and min_cap <= buf.cap - (buf.cap >> 6)) {
            self.slideTo(rt.heap, 0);
            return;
        }

        return self.reallocBuffer(rt, min_cap, 0);
    }

    /// Make room for `n` elements in front of the live range, so `unshift` can write
    /// them without disturbing what is already there.
    fn ensureFrontRoom(self: *RArray, rt: *Runtime, n: usize) !void {
        if (self.isShared()) return self.reallocBuffer(rt, self.len() + n, n);
        const buf = self.buffer();
        if (self.start >= n) return;

        // Repositioning beats allocating while it leaves room to unshift into again,
        // or a full array would move on every call. Nearly all the free space goes in
        // front, a sixteenth stays behind for `push`: both splits are CRuby's, in
        // `make_room_for_unshift` and `ary_modify_for_unshift`.
        const needed = self.len() + n;
        if (needed < buf.cap - (buf.cap >> 6)) {
            var slack = buf.cap - needed;
            slack -= slack >> 4;
            self.slideTo(rt.heap, n + slack);
            return;
        }

        return self.reallocBuffer(rt, needed, n);
    }

    /// Move onto a fresh buffer of this array's own, with room for `min_cap` elements, the
    /// live range placed to start at `new_start`.
    fn reallocBuffer(self: *RArray, rt: *Runtime, min_cap: usize, new_start: usize) !void {
        if (min_cap > max_len) return rt.raiseWith(rt.eArgumentError, "array size too big");
        const scope = rt.newScope();
        defer scope.release();
        const arr = scope.hold(RArray, Value.fromHeapPtr(self));

        var new_cap: usize = undefined;
        if (arr.ptr().isShared()) {
            // The shared buffer's size says nothing about this array. Leave some spare
            // room only if it is growing.
            const n = arr.ptr().len();
            new_cap = if (min_cap > n) min_cap + min_cap / 4 else @max(n, 1);
        } else {
            new_cap = @max(arr.ptr().buffer().cap, 1);
            while (new_cap < min_cap) new_cap *= 2;
        }
        new_cap = @min(new_cap, max_len);

        // Allocating the fresh buffer may collect and move `arr`, so read the old
        // buffer's contents only after re-deriving through the handle.
        const fresh = scope.holdRef(try ArrayBuffer.init(rt, new_cap));
        const src = arr.ptr().slice();
        const dst = fresh.get().cast(ArrayBuffer).items();
        @memset(dst[0..new_start], Value.qnil);
        for (dst[new_start..][0..src.len], src) |*slot, elem| rt.heap.writeRef(fresh.get(), slot, elem);

        rt.heap.writeRef(arr.get(), &arr.ptr().buf, fresh.get());
        if (arr.ptr().isShared()) object.setSharedBuffer(arr.get(), false);
        arr.ptr().start = @intCast(new_start);
        arr.ptr().setLen(src.len);
    }
};

/// A run of traced slots: an `RArray`'s storage, and a plain list where the VM needs one.
pub const ArrayBuffer = struct {
    header: ObjectHeader,
    /// Slots in use, all of which the collector traces.
    len: usize,
    cap: usize,

    /// Allocate an empty buffer with room for `cap` slots. The caller is
    /// responsible for rooting the result before its next allocation
    pub fn init(rt: *Runtime, cap: usize) !Value {
        const words = try rt.heap.allocCell(ArrayBuffer.cellSize(cap));
        const buf: *ArrayBuffer = @ptrCast(words.ptr);
        buf.* = .{ .header = .{ .bits = .{ .layout = .array_buffer } }, .len = 0, .cap = cap };
        return Value.fromHeapPtr(buf);
    }

    /// Total cell size for a buffer of `cap` slots, aligned for the next object.
    pub fn cellSize(cap: usize) usize {
        return std.mem.alignForward(usize, @sizeOf(ArrayBuffer) + cap * @sizeOf(Value), @alignOf(ArrayBuffer));
    }

    inline fn items(self: *ArrayBuffer) [*]Value {
        const base: [*]u8 = @ptrCast(self);
        return @ptrCast(@alignCast(base + @sizeOf(ArrayBuffer)));
    }

    pub fn slice(self: *ArrayBuffer) []Value {
        return self.items()[0..self.len];
    }

    pub fn push(self: *ArrayBuffer, heap: *Heap, v: Value) void {
        std.debug.assert(self.len < self.cap);
        heap.writeRef(Value.fromHeapPtr(self), &self.items()[self.len], v);
        self.len += 1;
    }

    pub inline fn get(self: *ArrayBuffer, idx: usize) Value {
        std.debug.assert(idx < self.len); // bounds-checking is the caller's job
        return self.items()[idx];
    }
};

const testing = std.testing;

/// Assert an Array holds exactly these fixnums.
pub fn expectInts(want: []const i64, got: Value) !void {
    const arr = got.cast(RArray);
    try testing.expectEqual(want.len, arr.len());
    for (want, 0..) |n, i| try testing.expectEqual(Value.fromInt(n), try arr.get(@intCast(i)));
}

const RClass = @import("class.zig").RClass;
const RString = @import("string.zig").RString;
const Process = @import("process.zig").Process;

test "the Array builtins that walk with a block answer in order" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = (try vm.evalString(mem,
        \\pairs = []
        \\[10, 20].each_with_index { |x, i| pairs << [x, i] }
        \\cmd = [1]
        \\cmd.push(2, 3)
        \\cmd.unshift(0)
        \\[[nil, false].any?, [nil, 1].any?, [1, 2, 3].any? { |x| x > 2 },
        \\ [1, 2, 3].any? { |x| x > 5 }, [1, 2].map { |x| x + 1 }, pairs, cmd]
    )).cast(RArray);

    // `any?` without a block tests truthiness, and with one tests what it answered.
    try testing.expectEqual(Value.qfalse, try v.get(0));
    try testing.expectEqual(Value.qtrue, try v.get(1));
    try testing.expectEqual(Value.qtrue, try v.get(2));
    try testing.expectEqual(Value.qfalse, try v.get(3));

    const mapped = (try v.get(4)).cast(RArray);
    try testing.expectEqual(Value.fromInt(2), try mapped.get(0));
    try testing.expectEqual(Value.fromInt(3), try mapped.get(1));

    // `each_with_index` yields the element and its index, in order.
    const pairs = (try v.get(5)).cast(RArray);
    try testing.expectEqual(2, pairs.len());
    try testing.expectEqual(Value.fromInt(10), try (try pairs.get(0)).cast(RArray).get(0));
    try testing.expectEqual(Value.fromInt(0), try (try pairs.get(0)).cast(RArray).get(1));
    try testing.expectEqual(Value.fromInt(20), try (try pairs.get(1)).cast(RArray).get(0));
    try testing.expectEqual(Value.fromInt(1), try (try pairs.get(1)).cast(RArray).get(1));

    // `push` takes several at once and `unshift` puts one at the front; both
    // answer the receiver, so these landed on the same array.
    const cmd = (try v.get(6)).cast(RArray);
    try testing.expectEqual(4, cmd.len());
    var i: i64 = 0;
    while (i < 4) : (i += 1) {
        try testing.expectEqual(Value.fromInt(i), try cmd.get(i));
    }
}

test "Enumerable answers from `each` alone, on a class that defines nothing else" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // No Array in sight: the module reaches the elements only by yielding through
    // `each`. That is what makes these generic rather than Array's own.
    const v = (try vm.evalString(mem,
        \\class Countdown
        \\  include Enumerable
        \\  def initialize n
        \\    @n = n
        \\  end
        \\  def each
        \\    i = @n
        \\    until i.equal? 0
        \\      yield i
        \\      i = i.pred
        \\    end
        \\    self
        \\  end
        \\end
        \\c = Countdown.new(4)
        \\[c.to_a, c.map { |x| x * 2 }, c.select { |x| x > 2 }, c.inject { |a, b| a + b },
        \\ c.first, c.first(2), c.count, c.find { |x| x < 3 }, c.include?(3),
        \\ c.any? { |x| x > 3 }, c.none? { |x| x > 9 }, c.flat_map { |x| [x, x] }]
    )).cast(RArray);

    try expectInts(&.{ 4, 3, 2, 1 }, try v.get(0));
    try expectInts(&.{ 8, 6, 4, 2 }, try v.get(1));
    try expectInts(&.{ 4, 3 }, try v.get(2));
    try testing.expectEqual(Value.fromInt(10), try v.get(3));
    try testing.expectEqual(Value.fromInt(4), try v.get(4));
    try expectInts(&.{ 4, 3 }, try v.get(5));
    try testing.expectEqual(Value.fromInt(4), try v.get(6));
    try testing.expectEqual(Value.fromInt(2), try v.get(7));
    try testing.expectEqual(Value.qtrue, try v.get(8));
    try testing.expectEqual(Value.qtrue, try v.get(9));
    try testing.expectEqual(Value.qtrue, try v.get(10));
    // One level of flattening, as in CRuby.
    try expectInts(&.{ 4, 4, 3, 3, 2, 2, 1, 1 }, try v.get(11));
}

test "Array#sum and Enumerable#sum compensate Float rounding as CRuby's Kahan-Babuska does" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby. Integers and Rationals add
    // exactly until the first Float, and a large term cancelling out does not
    // take a small one with it.
    const out = try vm.evalString(mem,
        \\xs = [[1e100, 1.0, -1e100], [0.1, 0.2, 0.3], [3, 0.1, 0.2, 0.3], [1r/3, 0.1, 1e100, -1e100], [1e100, 1.0, -1e100, 1r], [0.1, 2**70, 0.2],
        \\      [Float::INFINITY, 1.0], [1.0, Float::INFINITY, 1e100], [1, 2r, 3], [1e16, 1.0, -1e16], [1.0, 1e100, 1.0, -1e100]]
        \\[xs.map(&:sum), xs.map { _1.each.sum }, [[0.1, 0.2, 0.3].sum(0.0), [Float::INFINITY, -Float::INFINITY].sum.nan?,
        \\ [Float::NAN, Float::INFINITY].each.sum.nan?, [1e100, 1.0, -1e100].sum { _1 * 2 }, [1e100, 1.0, -1e100].each.sum { _1 * 2 },
        \\ ([0.5, "a"].sum rescue $!.class), ["a", "b"].each.sum("")]].inspect
    );
    try testing.expectEqualStrings(
        \\[[1.0, 0.6, 3.6, 0.43333333333333335, 2.0, 1.1805916207174113e+21, Infinity, Infinity, (6/1), 1.0, 2.0], [1.0, 0.6, 3.6, 0.43333333333333335, 2.0, 1.1805916207174113e+21, Infinity, Infinity, (6/1), 1.0, 2.0], [0.6, true, true, 2.0, 2.0, TypeError, "ab"]]
    , out.cast(RString).slice());
}

test "Array reaches the Enumerable methods it does not specialize" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `inject` reads its arguments four ways, and the symbol forms need no block.
    const v = (try vm.evalString(mem,
        \\a = [3, 1, 4, 1, 5]
        \\slices = []
        \\a.each_slice(2) { |g| slices << g }
        \\windows = []
        \\a.each_cons(4) { |w| windows << w }
        \\[a.inject { |m, x| m + x }, a.inject(100) { |m, x| m + x }, a.inject(:+),
        \\ a.inject(100, :+), a.reduce(:+), a.reject { |x| x > 2 }, a.partition { |x| x > 2 },
        \\ a.filter_map { |x| x * 10 if x > 2 }, slices, windows, a.entries, a.to_a.equal?(a)]
    )).cast(RArray);

    try testing.expectEqual(Value.fromInt(14), try v.get(0));
    try testing.expectEqual(Value.fromInt(114), try v.get(1));
    try testing.expectEqual(Value.fromInt(14), try v.get(2));
    try testing.expectEqual(Value.fromInt(114), try v.get(3));
    try testing.expectEqual(Value.fromInt(14), try v.get(4));
    try expectInts(&.{ 1, 1 }, try v.get(5));

    const parts = (try v.get(6)).cast(RArray);
    try expectInts(&.{ 3, 4, 5 }, try parts.get(0));
    try expectInts(&.{ 1, 1 }, try parts.get(1));

    try expectInts(&.{ 30, 40, 50 }, try v.get(7));

    // The last slice is short; a window shorter than `n` is never yielded.
    const slices = (try v.get(8)).cast(RArray);
    try testing.expectEqual(3, slices.len());
    try expectInts(&.{ 3, 1 }, try slices.get(0));
    try expectInts(&.{ 4, 1 }, try slices.get(1));
    try expectInts(&.{5}, try slices.get(2));

    const windows = (try v.get(9)).cast(RArray);
    try testing.expectEqual(2, windows.len());
    try expectInts(&.{ 3, 1, 4, 1 }, try windows.get(0));
    try expectInts(&.{ 1, 4, 1, 5 }, try windows.get(1));

    try expectInts(&.{ 3, 1, 4, 1, 5 }, try v.get(10));
    // `Array#to_a` is the specialization: self, not a copy.
    try testing.expectEqual(Value.qtrue, try v.get(11));
}

test "Array() tries to_ary, then to_a, then wraps the value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\a = Object.new
        \\def a.to_ary = [1, 2]
        \\b = Object.new
        \\def b.to_a = [3]
        \\c = Object.new
        \\def c.to_ary = nil
        \\def c.to_a = [4]
        \\d = Object.new
        \\def d.to_ary = nil
        \\e = Object.new
        \\def e.to_ary = 5
        \\f = Object.new
        \\def f.to_a = "x"
        \\x = [9]
        \\[Array(nil), Array([1]), Array(x).equal?(x), Array(1), Array("ab"), Array(:s), Array(a), Array(b), Array(c),
        \\ Array(d).size, t { Array(e) }, t { Array(f) }, t { Object.new.Array(1) }.first].inspect
    );
    try testing.expectEqualStrings(
        \\[[], [1], true, [1], ["ab"], [:s], [1, 2], [3], [4], 1, [TypeError, "can't convert Object into Array (Object#to_ary gives Integer)"], [TypeError, "can't convert Object into Array (Object#to_a gives String)"], NoMethodError]
    , v.cast(RString).slice());
}

test "Array#== compares element-wise, identity first, and asks a to_ary object back" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\o = Object.new
        \\def o.to_ary = [1]
        \\def o.==(x) = :called
        \\x = Object.new
        \\def x.==(y) = false
        \\[[1, 2] == [1, 2], [1, 2] == [1, 3], [1] == [1, 2], [] == [], [1] == 1, [1] == o, [[1, [2]]] == [[1, [2]]],
        \\ [1.0] == [1], [x] == [x], [1] == nil, [1, 2] != [1, 2], ["a"] == ["a"]].inspect
    );
    try testing.expectEqualStrings("[true, false, false, true, false, true, true, true, true, false, false, true]", v.cast(RString).slice());
}

test "Array#index finds by identity-then-==, or by block, and an argument wins" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    vm.setRelaxed();

    // `index(2) { true }` warns that the block goes unused; catch it rather than
    // letting it reach stderr.
    const v = try vm.evalString(mem,
        \\$w = []
        \\def Warning.warn(msg, category: nil) = $w << msg
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\x = Object.new
        \\def x.==(o) = false
        \\[[1, 2, 3, 2].index(2), [1, 2].index(9), [1, 2, 3].index { |v| v > 1 }, [1].index { false }, [nil, 1].index(nil),
        \\ [x].index(x), [1.0].index(1), [1, 2].index(2) { true }, [].index(1), [1, 2, 3].find_index(3),
        \\ [4, 5].find_index { |v| v == 5 }, t { [1, 2].index(1, 2) }].inspect
    );
    try testing.expectEqualStrings(
        \\[1, nil, 1, nil, 0, 0, 0, 1, nil, 2, 1, [ArgumentError, "wrong number of arguments (given 2, expected 0..1)"]]
    , v.cast(RString).slice());
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "$w == [\"warning: given block not used\\n\"]"));
}

test "Array#clear empties the array in place, and a frozen one raises even when empty" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\a = [1, 2, 3]
        \\b = a.clear
        \\r = [a.dup, b.equal?(a), a.size]
        \\a << 4
        \\c = [1, 2]
        \\c.shift
        \\c.clear
        \\c.push(9)
        \\f = [[1].freeze, [].freeze].map do |x|
        \\  x.clear
        \\rescue FrozenError => e
        \\  e.class
        \\end
        \\[r, a, c, f].inspect
    );
    try testing.expectEqualStrings("[[[], true, 0], [4], [9], [FrozenError, FrozenError]]", v.cast(RString).slice());
}

test "Array#compact drops only nils, into a new plain Array" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class A < Array; end
        \\a = A.new
        \\a << 1
        \\a << nil
        \\x = [1]
        \\[[1, nil, 2, nil].compact, [].compact, [nil].compact, a.compact.class, [false, nil].compact, x.compact.equal?(x)].inspect
    );
    try testing.expectEqualStrings("[[1, 2], [], [], Array, [false], false]", v.cast(RString).slice());
}

test "Array#uniq keeps the first of each eql? element, and uniq! does it in place or returns nil" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class A < Array; end
        \\a = [1, 1.0, "a", "a", [1], [1], nil, nil, :x, 1]
        \\b = [1, 2, 2]
        \\sub = A.new
        \\sub << 1
        \\sub << 1
        \\err = begin; [1, 2].freeze.uniq!; rescue FrozenError => e; e.message; end
        \\[a.uniq, a.uniq!, a.uniq!, [].uniq!, [1, 2].uniq!, [3, 4, 5, 6].uniq! { |x| x % 2 }, [1, 2].uniq { 0 },
        \\ b.uniq!.equal?(b), sub.uniq.class, sub.uniq!.class, err].inspect
    );
    try testing.expectEqualStrings(
        \\[[1, 1.0, "a", [1], nil, :x], [1, 1.0, "a", [1], nil, :x], nil, nil, nil, [3, 4], [1], true, Array, A, "can't modify frozen Array: [1, 2]"]
    , v.cast(RString).slice());
}

test "Array#join concatenates with the separator, flattening nested arrays" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    for ([_]struct { src: []const u8, want: []const u8 }{
        .{ .src = "[].join", .want = "" },
        .{ .src = "[1, 2, 3].join", .want = "123" },
        .{ .src = "[1, 2].join(\"-\")", .want = "1-2" },
        // A nested array joins in place, with the separator running through it.
        .{ .src = "[1, [2, [3]]].join(\"-\")", .want = "1-2-3" },
        // An empty one contributes nothing but still sits between two separators.
        .{ .src = "[1, [], 2].join(\"-\")", .want = "1--2" },
        // Elements go through `to_s`, and a nil separator means none at all.
        .{ .src = "[nil, 1].join(\"-\")", .want = "-1" },
        .{ .src = "[1, 2].join(nil)", .want = "12" },
        // The same array twice over is not a cycle.
        .{ .src = "b = [1, 2]; [b, b].join(\"-\")", .want = "1-2-1-2" },
    }) |c| {
        try testing.expectEqualStrings(c.want, (try vm.evalString(mem, c.src)).cast(RString).slice());
    }
}

test "Array#join raises on a cycle and on a separator that is not a String" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const cycle = try vm.expectRaises(mem, vm.eArgumentError(), "a = [1]; a << a; a.join(\"-\")");
    try testing.expectEqualStrings("recursive array join", cycle.getMessage().?.slice());

    const sep = try vm.expectRaises(mem, vm.eTypeError(), "[1, 2].join(5)");
    try testing.expectEqualStrings("no implicit conversion of Integer into String", sep.getMessage().?.slice());
}

test "Array#shift removes and answers with the first element" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, 2, 3]
        \\front = x.shift
        \\[front, x.length, x[0], x[1], x[2]]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.fromInt(1), try arr.get(0));
    try testing.expectEqual(Value.fromInt(2), try arr.get(1));
    try testing.expectEqual(Value.fromInt(2), try arr.get(2));
    try testing.expectEqual(Value.fromInt(3), try arr.get(3));
    try testing.expectEqual(Value.qnil, try arr.get(4));
}

test "Array#shift answers nil once the array is empty" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Draining and shifting again stays nil rather than running the length negative.
    for ([_][]const u8{
        "[].shift.nil?",
        "x = [1]; x.shift; x.shift.nil?",
        "x = [1]; x.shift; x.shift; x.length.equal?(0)",
    }) |src| {
        try testing.expectEqual(Value.qtrue, try vm.evalString(mem, src));
    }
}

test "Array#shift raises on a frozen array, empty or not" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The modify check comes first, so an empty frozen array raises instead of
    // answering nil. Unlike `delete`, which only raises when it would remove one.
    const empty = try vm.expectRaises(mem, vm.eFrozenError(), "[].freeze.shift");
    try testing.expectEqualStrings("can't modify frozen Array: []", empty.getMessage().?.slice());

    const full = try vm.expectRaises(mem, vm.eFrozenError(), "[1].freeze.shift");
    try testing.expectEqualStrings("can't modify frozen Array: [1]", full.getMessage().?.slice());
}

test "Array#shift keeps its order across both of its strategies" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // 20 elements: the early shifts bump `start`, and once the length falls under
    // `behead_move_max` the survivors move instead. Both paths run in this one walk.
    const arr = (try vm.evalString(mem,
        \\x = []
        \\20.times { |i| x << i }
        \\10.times { x.shift }
        \\x
    )).cast(RArray);

    try testing.expectEqual(10, arr.len());
    var i: i64 = 0;
    while (i < 10) : (i += 1) {
        try testing.expectEqual(Value.fromInt(i + 10), try arr.get(i));
    }
    try testing.expectEqual(Value.qnil, try arr.get(10));
}

test "a push/shift queue reuses the space the shifts freed" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // One in, one out, a thousand times. `start` creeps toward the end of the buffer
    // and the live range slides back to the front when the tail runs out.
    const arr = (try vm.evalString(mem,
        \\q = [1, 2, 3]
        \\1000.times { |i| q << i; q.shift }
        \\q
    )).cast(RArray);

    try testing.expectEqual(3, arr.len());
    try testing.expectEqual(Value.fromInt(997), try arr.get(0));
    try testing.expectEqual(Value.fromInt(998), try arr.get(1));
    try testing.expectEqual(Value.fromInt(999), try arr.get(2));
    // Bounded: without the slide-back the buffer would have doubled past 1000.
    try testing.expect(arr.buffer().cap < 64);
}

test "unshift prepends, in argument order, and answers self" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const arr = (try vm.evalString(mem,
        \\a = [3]
        \\a.unshift(2)
        \\a.unshift(0, 1).equal?(a) ? a : :not_self
    )).cast(RArray);

    try testing.expectEqual(4, arr.len());
    for (0..4) |i| try testing.expectEqual(Value.fromInt(@intCast(i)), try arr.get(@intCast(i)));
}

test "unshift with no arguments is a no-op" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const arr = (try vm.evalString(mem, "a = [1, 2]; a.unshift; a")).cast(RArray);
    try testing.expectEqual(2, arr.len());
    try testing.expectEqual(Value.fromInt(1), try arr.get(0));
}

test "unshift takes the room a shift left, without reallocating" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // 20 elements puts `behead` on its `start`-bumping path, so the shifts leave a
    // gap in front. The unshifts must land in that gap rather than grow the buffer.
    const arr = (try vm.evalString(mem,
        \\x = []
        \\20.times { |i| x << i }
        \\5.times { x.shift }
        \\5.times { |i| x.unshift(100 + i) }
        \\x
    )).cast(RArray);

    try testing.expectEqual(20, arr.len());
    try testing.expectEqual(Value.fromInt(104), try arr.get(0));
    try testing.expectEqual(Value.fromInt(100), try arr.get(4));
    try testing.expectEqual(Value.fromInt(5), try arr.get(5));
    try testing.expectEqual(Value.fromInt(19), try arr.get(19));
    // The gap held all five: no doubling past the 32 the 20 pushes reached.
    try testing.expect(arr.buffer().cap <= 32);
}

test "a shift/unshift deque stays bounded" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The mirror of the push/shift queue: repeated unshifts exhaust the front slack,
    // and each reposition leaves most of the free space in front again.
    const arr = (try vm.evalString(mem,
        \\q = [1, 2, 3]
        \\1000.times { |i| q.unshift(i); q.pop }
        \\q
    )).cast(RArray);

    try testing.expectEqual(3, arr.len());
    try testing.expectEqual(Value.fromInt(999), try arr.get(0));
    try testing.expectEqual(Value.fromInt(998), try arr.get(1));
    try testing.expectEqual(Value.fromInt(997), try arr.get(2));
    try testing.expect(arr.buffer().cap < 64);
}

test "the offset a shift leaves behind is invisible to the rest of Array" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // One shift of a 20-element array moves `start` without moving the survivors.
    // Everything else works in logical indices and must not notice the difference.
    const v = try vm.evalString(mem,
        \\x = []
        \\20.times { |i| x << i }
        \\x.shift
        \\y = x.dup
        \\x[25] = 99
        \\[x.length, x[0], x[18], x[20].nil?, x[25], x.include?(1), x.include?(0),
        \\ y.length, y[0], y[18], y.first]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.fromInt(26), try arr.get(0)); // grown by `x[25] =`
    try testing.expectEqual(Value.fromInt(1), try arr.get(1));
    try testing.expectEqual(Value.fromInt(19), try arr.get(2));
    try testing.expectEqual(Value.qtrue, try arr.get(3)); // the gap the grow left
    try testing.expectEqual(Value.fromInt(99), try arr.get(4));
    try testing.expectEqual(Value.qtrue, try arr.get(5));
    try testing.expectEqual(Value.qfalse, try arr.get(6)); // 0 was shifted off
    // `dup` copies the live range, so the copy starts back at offset 0.
    try testing.expectEqual(Value.fromInt(19), try arr.get(7));
    try testing.expectEqual(Value.fromInt(1), try arr.get(8));
    try testing.expectEqual(Value.fromInt(19), try arr.get(9));
    try testing.expectEqual(Value.fromInt(1), try arr.get(10));
}

test "Array#delete compacts correctly on an array that has been shifted" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `delete` walks and compacts in place, so it has to respect the offset.
    const v = try vm.evalString(mem,
        \\x = []
        \\20.times { |i| x << i }
        \\x.shift
        \\removed = x.delete(5)
        \\[removed, x.length, x[0], x[3], x[4], x.include?(5)]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.fromInt(5), try arr.get(0));
    try testing.expectEqual(Value.fromInt(18), try arr.get(1));
    try testing.expectEqual(Value.fromInt(1), try arr.get(2));
    try testing.expectEqual(Value.fromInt(4), try arr.get(3));
    try testing.expectEqual(Value.fromInt(6), try arr.get(4));
    try testing.expectEqual(Value.qfalse, try arr.get(5));
}

test "Array#delete removes every match and answers with the last one removed" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, 2, 1, 3, 1]
        \\removed = x.delete(1)
        \\[removed, x.length, x[0], x[1]]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.fromInt(1), try arr.get(0));
    try testing.expectEqual(Value.fromInt(2), try arr.get(1));
    try testing.expectEqual(Value.fromInt(2), try arr.get(2));
    try testing.expectEqual(Value.fromInt(3), try arr.get(3));
}

test "Array#delete compares with == , not identity" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Two distinct String objects with equal contents: identity would miss.
    const v = try vm.evalString(mem,
        \\x = ["ab"]
        \\removed = x.delete("a" + "b")
        \\[x.length, removed == "ab"]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.fromInt(0), try arr.get(0));
    try testing.expectEqual(Value.qtrue, try arr.get(1));
}

test "Array#delete answers nil on a miss, leaving the array alone" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, 2]
        \\[x.delete(9), x.length]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.qnil, try arr.get(0));
    try testing.expectEqual(Value.fromInt(2), try arr.get(1));
}

test "Array#delete raises on a frozen array only when it would remove something" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const ex = try vm.expectRaises(mem, vm.eFrozenError(), "x = [1].freeze; x.delete(1)");
    try testing.expectEqualStrings("can't modify frozen Array: [1]", ex.getMessage().?.slice());
}

test "Array#[] with a range answers the slice it covers" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // An omitted bound is open: `[1..]` runs to the end, `[..n]` starts at the front.
    for ([_]struct { src: []const u8, want: i64 }{
        .{ .src = "[1, 2, 3, 4][1..].length", .want = 3 },
        .{ .src = "[1, 2, 3, 4][1..][0]", .want = 2 },
        .{ .src = "[1, 2, 3, 4][..1].length", .want = 2 },
        .{ .src = "[1, 2, 3, 4][..1][0]", .want = 1 },
        // A negative bound counts back from the end, as an integer index does.
        .{ .src = "[1, 2, 3, 4][-2..].length", .want = 2 },
        .{ .src = "[1, 2, 3, 4][1..-2].length", .want = 2 },
        // The end clamps to the length; an exclusive end drops the last one.
        .{ .src = "[1, 2, 3, 4][1..10].length", .want = 3 },
        .{ .src = "[1, 2, 3, 4][1...3].length", .want = 2 },
        // Starting at the length is the empty slice, and so is a backwards range.
        .{ .src = "[1, 2, 3, 4][4..].length", .want = 0 },
        .{ .src = "[1, 2, 3, 4][2..1].length", .want = 0 },
        .{ .src = "[][0..].length", .want = 0 },
    }) |c| {
        try testing.expectEqual(Value.fromInt(c.want), try vm.evalString(mem, c.src));
    }

    // Starting past the length is nil rather than an empty slice or an error.
    for ([_][]const u8{
        "[1, 2, 3, 4][5..].nil?",
        "[1, 2, 3, 4][-5..].nil?",
        "[][1..].nil?",
    }) |src| {
        try testing.expectEqual(Value.qtrue, try vm.evalString(mem, src));
    }

    // The slice is a new Array, so writing to it leaves the original alone.
    try testing.expectEqual(Value.fromInt(1), try vm.evalString(mem,
        \\a = [1, 2, 3]
        \\b = a[0..]
        \\b[0] = 9
        \\a[0]
    ));

    const ex = try vm.expectRaises(mem, vm.eTypeError(), "[1, 2, 3]['x'..]");
    try testing.expectEqualStrings("no implicit conversion of String into Integer", ex.getMessageSlice().?);
}

test "Array#include? searches by ==" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, "ab", 3]
        \\[x.include?("a" + "b"), x.include?(2), [].include?(nil)]
    );
    const arr = v.cast(RArray);
    try testing.expectEqual(Value.qtrue, try arr.get(0));
    try testing.expectEqual(Value.qfalse, try arr.get(1));
    try testing.expectEqual(Value.qfalse, try arr.get(2));
}

test "a frozen array raises FrozenError from every mutator" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const push = try vm.expectRaises(mem, vm.eFrozenError(), "x = [1].freeze; x << 2");
    try testing.expectEqualStrings("can't modify frozen Array: [1]", push.getMessage().?.slice());

    const assign = try vm.expectRaises(mem, vm.eFrozenError(), "x = [1].freeze; x[0] = 2");
    try testing.expectEqualStrings("can't modify frozen Array: [1]", assign.getMessage().?.slice());

    // Frozen is checked ahead of the no-argument shortcut, so this raises too.
    const unshift = try vm.expectRaises(mem, vm.eFrozenError(), "x = [1].freeze; x.unshift");
    try testing.expectEqualStrings("can't modify frozen Array: [1]", unshift.getMessage().?.slice());
}

test "an array grows past its initial capacity, preserving its elements" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const arr = (try vm.evalString(mem, "arr = []; 100.times { |i| arr << i }; arr")).cast(RArray);

    // The array grew: same handle, but a fresh (larger) buffer.
    try testing.expectEqual(100, arr.len());
    try testing.expect(arr.buffer().cap >= 100);

    // Every element survived the reallocation, in order.
    var i: i64 = 0;
    while (i < 100) : (i += 1) {
        try testing.expectEqual(Value.fromInt(i), try arr.get(i));
    }
    try testing.expectEqual(Value.qnil, try arr.get(100));
}

test "Array: we can make one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[].length");

    try testing.expectEqual(Value.fromInt(0), v);
}

test "array with literals" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[1, 2, 3][1]");

    try testing.expectEqual(Value.fromInt(2), v);
}

test "array get last" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[1, 2, 3][-1]");

    try testing.expectEqual(Value.fromInt(3), v);
}

test "array returns nil on oob" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "[][1]");

    try testing.expectEqual(Value.qnil, v);
}

test "array push works" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "x = []; x << 1; x[0] + x.length");

    try testing.expectEqual(Value.fromInt(2), v);
}

test "array index assignment returns the assigned value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem, "x = []; x[0] = 42");

    try testing.expectEqual(Value.fromInt(42), v);
}

test "array index assignment grows the array, filling the gap with nil" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Assigning past the end grows well beyond the initial capacity of 4.
    const v = try vm.evalString(mem, "x = []; x[10] = 7; x[10] + x.length");

    try testing.expectEqual(Value.fromInt(18), v); // 7 + length 11
}

test "Array.new fills a fresh Array" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A size alone fills with nil; a second argument is the element; a block is
    // asked for each index and supersedes the default, with a warning we catch
    // rather than let reach stderr.
    _ = try vm.evalString(mem,
        \\$w = []
        \\def Warning.warn(msg, category: nil) = $w << msg
    );
    try expectInts(&.{ 0, 3, 7, 7, 4 }, try vm.evalString(mem,
        \\ [Array.new.length, Array.new(3).length,
        \\  Array.new(3, 7)[0], Array.new(3, 7)[2],
        \\  Array.new(3, 7) { |i| i + 2 }[2]]
    ));

    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "$w == [\"warning: block supersedes default value argument\\n\"]"));

    try testing.expectEqual(Value.qnil, try vm.evalString(mem, "Array.new(3)[1]"));
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem, "Array.new(2).is_a?(Array)"));

    // The Array is the receiver `Class#new` allocated, so a subclass stays itself
    // and the result is an ordinary mutable Array.
    try testing.expectEqual(Value.qtrue, try vm.evalString(mem,
        \\ class Sized < Array; end
        \\ a = Sized.new(2, 0)
        \\ a[0] = 9
        \\ a.is_a?(Sized) && a[0].equal?(9) && a.length.equal?(2)
    ));
}

test "Array.new refuses a negative size and a size it cannot convert" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = (try vm.evalString(mem,
        \\ def t
        \\   yield
        \\ rescue => e
        \\   e.message
        \\ end
        \\ [t { Array.new(-1) }, t { Array.new("3") }]
    )).cast(RArray);

    try testing.expectEqualStrings("negative array size", (try out.get(0)).cast(RString).slice());
    try testing.expectEqualStrings("no implicit conversion of String into Integer", (try out.get(1)).cast(RString).slice());
}

test "Array#[] with a start and a length answers a slice" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectInts(&.{ 1, 2 }, try vm.evalString(mem, "[1, 2, 3, 4, 5][0, 2]"));
    // The length is clamped to what is left, and a negative start counts from the end.
    try expectInts(&.{ 2, 3, 4, 5 }, try vm.evalString(mem, "[1, 2, 3, 4, 5][1, 10]"));
    try expectInts(&.{ 4, 5 }, try vm.evalString(mem, "[1, 2, 3, 4, 5][-2, 2]"));
    // One past the end is the empty slice; further out, a start before the beginning,
    // or a negative length is nil.
    try expectInts(&.{}, try vm.evalString(mem, "[1, 2, 3, 4, 5][5, 1]"));
    try testing.expect((try vm.evalString(mem, "[1, 2, 3, 4, 5][6, 1]")).isNil());
    try testing.expect((try vm.evalString(mem, "[1, 2, 3, 4, 5][-6, 1]")).isNil());
    try testing.expect((try vm.evalString(mem, "[1, 2, 3, 4, 5][1, -1]")).isNil());

    _ = try vm.expectRaises(mem, vm.eArgumentError(), "[1, 2][0, 1, 2]");
    _ = try vm.expectRaises(mem, vm.eTypeError(), "[1, 2][\"x\", 1]");
}

test "max and min compare by <=> or the block, and refuse what they cannot compare" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\[[3, 1, 2].max, [3, 1, 2].min, [].max, ["bb", "a", "ccc"].max, [1, 2.5, 2].max, [3, 1, 2].max { |a, b| b <=> a },
        \\ %w[a bb c].min { |a, b| a.size <=> b.size }, t { [1, "a"].max }, t { [1, 2].max { nil } }, [2**70, 5].max, [5].min].inspect
    );
    try testing.expectEqualStrings(
        \\[3, 1, nil, "ccc", 2.5, 1, "a", [ArgumentError, "comparison of String with 1 failed: comparator returned nil"], [ArgumentError, "comparison of Integer with 1 failed: comparator returned nil"], 1180591620717411303424, 5]
    , v.cast(RString).slice());
}

test "Arrays hash and eql? by their elements, so they work as Hash keys" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\ [[1, "a"].hash == [1, "a"].hash, [1, 2].hash == [2, 1].hash, [].hash == [].hash,
        \\  [2**70].hash == [2**70].hash, [1].eql?([1]), [1].eql?([1.0]), [1] == [1.0],
        \\  {[1, [2, "x"]] => :hit}[[1, [2, "x"]]]].inspect
    );
    // `eql?` is element `eql?`, so 1 and 1.0 differ where `==` lets them match.
    try testing.expectEqualStrings("[true, false, true, true, true, false, true, :hit]", out.cast(RString).slice());

    _ = try vm.expectRaises(mem, vm.eTypeError(),
        \\ o = Object.new
        \\ def o.hash = "nope"
        \\ [o].hash
    );
}

test "a recursive Array hashes and compares instead of overflowing the stack" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The recursion guard answers the inner call: 0 for `hash`, true for `==` and
    // `eql?` on a pair already being compared. Two Arrays that each contain
    // themselves are equal, and `a == [1, c]` still finds the 1 versus `[1]`.
    const out = try vm.evalString(mem,
        \\ a = [1]; a << a
        \\ b = [1]; b << b
        \\ c = [[1]]
        \\ [a.hash == b.hash, a == b, a.eql?(b), a == [1, c], {a => :hit}[b]].inspect
    );
    try testing.expectEqualStrings("[true, true, true, false, :hit]", out.cast(RString).slice());
}

test "the recursion guard is left by a raise" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A guard entry the raise left behind would make the second `a == b` look
    // recursive, and so true.
    const out = try vm.evalString(mem,
        \\ class Once
        \\   def initialize = @armed = true
        \\   def ==(o)
        \\     if @armed
        \\       @armed = false
        \\       raise "once"
        \\     end
        \\     false
        \\   end
        \\ end
        \\ a = [Once.new]
        \\ b = [Once.new]
        \\ first = begin; a == b; rescue => e; e.message; end
        \\ [first, a == b].inspect
    );
    try testing.expectEqualStrings("[\"once\", false]", out.cast(RString).slice());
}

test "Array#last returns the last element, or the last n as a new Array" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\x = [1, 2, 3]
        \\neg = begin
        \\  x.last(-1)
        \\rescue ArgumentError => e
        \\  e.message
        \\end
        \\[x.last, [].last, x.last(2), x.last(0), x.last(5), neg].inspect
    );
    try testing.expectEqualStrings("[3, nil, [2, 3], [], [1, 2, 3], \"negative array size\"]", v.cast(RString).slice());
}

test "Array#flatten opens nested arrays to a depth, through to_ary, and refuses a cycle" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class AryLike
        \\  def to_ary = [8, 9]
        \\end
        \\a = [1]
        \\a << a
        \\cycle = begin
        \\  a.flatten
        \\rescue ArgumentError => e
        \\  e.message
        \\end
        \\[[1, [2, [3, [4]]]].flatten, [1, [2, [3, [4]]]].flatten(1), [1, [2]].flatten(0),
        \\ [1, AryLike.new].flatten, cycle, a.flatten(1).size].inspect
    );
    try testing.expectEqualStrings("[[1, 2, 3, 4], [1, 2, [3, [4]]], [1, [2]], [1, 8, 9], \"tried to flatten recursive array\", 3]", v.cast(RString).slice());
}

test "grep keeps the elements the pattern matches with ===, mapped through the block" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[%w[ab cd ae].grep(/a/), %w[ab cd ae].grep(/a/) { |x| x.upcase }, [1, :a, 2.0].grep(Numeric), (1..5).grep(2..3)].inspect
    );
    try testing.expectEqualStrings("[[\"ab\", \"ae\"], [\"AB\", \"AE\"], [1, 2.0], [2, 3]]", v.cast(RString).slice());
}

test "sort orders by <=> or the block, stays stable, and refuses an unordered pair" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\pairs = [[2, :a], [1, :b], [2, :c], [1, :d]]
        \\bad = begin; [1, nil].sort; rescue ArgumentError => e; e.message; end
        \\[[3, 1, 2].sort, [3, 1, 2].sort { |a, b| b <=> a }, %w[b a c].sort, [].sort,
        \\ pairs.sort { |x, y| x[0] <=> y[0] }, (1..4).sort { |a, b| b <=> a },
        \\ [3, 1, 2].sort_by { |x| -x }, bad].inspect
    );
    try testing.expectEqualStrings(
        "[[1, 2, 3], [3, 2, 1], [\"a\", \"b\", \"c\"], [], [[1, :b], [1, :d], [2, :a], [2, :c]], [4, 3, 2, 1], [3, 2, 1], \"comparison of Integer with nil failed: comparator returned nil\"]",
        out.cast(RString).slice(),
    );
}

test "Array#fetch returns the element at the index or handles defaults, blocks, and bounds" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\$VERBOSE = nil
        \\a = [10, 20, 30]
        \\class CustomInt; def to_int; 1; end; end
        \\errs = []
        \\begin; a.fetch(3); rescue IndexError => e; errs << e.message; end
        \\begin; a.fetch(-4); rescue IndexError => e; errs << e.message; end
        \\begin; [].fetch(0); rescue IndexError => e; errs << e.message; end
        \\begin; a.fetch("foo"); rescue TypeError => e; errs << e.message; end
        \\begin; a.fetch(1, 2, 3); rescue ArgumentError => e; errs << e.message; end
        \\[a.fetch(0),
        \\ a.fetch(-1),
        \\ a.fetch(CustomInt.new),
        \\ a.fetch(5, :default),
        \\ a.fetch(5) { |i| "missing #{i}" },
        \\ a.fetch(0, :default) { |i| "missing #{i}" },
        \\ a.fetch(5, :default) { |i| "missing #{i}" },
        \\ errs].inspect
    );
    try testing.expectEqualStrings(
        \\[10, 30, 20, :default, "missing 5", 10, "missing 5", ["index 3 outside of array bounds: -3...3", "index -4 outside of array bounds: -3...3", "index 0 outside of array bounds: 0...0", "no implicit conversion of String into Integer", "wrong number of arguments (given 3, expected 1..2)"]]
    , out.cast(RString).slice());
}

test "Array#reverse, reverse!, reverse_each and Enumerable#min_by/max_by, with and without a count" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\a = [1, 2, 3]
        \\r = a.reverse
        \\bang = a.reverse!
        \\frozen = begin; [1].freeze.reverse!; rescue FrozenError; :frozen; end
        \\[r, a, bang.equal?(a), [].reverse, [1, 2, 3].reverse_each.to_a, (1..3).reverse_each.to_a, frozen,
        \\ [3, 1, 2].min_by { |x| -x }, [3, 1, 2].max_by { |x| -x }, %w[bb a ccc].min_by(2, &:size), %w[bb a ccc].max_by(2, &:size),
        \\ [].min_by { |x| x }, [1, 2].min_by.class].inspect
    );
    try testing.expectEqualStrings(
        \\[[3, 2, 1], [3, 2, 1], true, [], [3, 2, 1], [3, 2, 1], :frozen, 3, 1, ["a", "bb"], ["ccc", "bb"], nil, Enumerator]
    , out.cast(RString).slice());
}

test "Array#eql? takes an element identical to its counterpart as equal, even NaN" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // CRuby's rb_eql checks identity before calling eql?, and NaN is not eql? to itself.
    const out = try vm.evalString(mem,
        \\x = Float::NAN
        \\[[x].eql?([x]), [[x]].eql?([[x]]), { x => [x] }.eql?({ x => [x] }), [x].eql?([0.0 / 0.0]), [x] == [x]].inspect
    );
    try testing.expectEqualStrings("[true, true, true, false, true]", out.cast(RString).slice());
}

test "an array keeps its first ivar in its fields word and spills the second" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    const out = try vm.evalString(mem,
        \\a = [1]
        \\a.instance_variable_set(:@a, "one")
        \\one = RubyVM::Shape.of(a)
        \\a.instance_variable_set(:@b, :two)
        \\two = RubyVM::Shape.of(a)
        \\20.times { |i| a << i }
        \\b = [9]
        \\b.instance_variable_set(:@c, 3)
        \\b.replace(a)
        \\[one.storage, one.capacity, two.storage, a.size, a.instance_variable_get(:@a), a.instance_variable_get(:@b),
        \\ b.instance_variable_get(:@a), b.instance_variable_get(:@c)].inspect
    );
    try testing.expectEqualStrings(
        "[:embedded, 1, :spilled, 21, \"one\", :two, nil, 3]",
        out.cast(RString).slice(),
    );
}

test "builtinAryNewCapa returns an empty array with exact capacity and validates bounds" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const rt = vm.runtime();
    const scope = rt.newScope();
    defer scope.release();

    const presized = scope.hold(RArray, try RArray.builtinAryNewCapa(rt, Value.fromInt(64)));
    const buf_before = presized.ptr().buf;
    try testing.expectEqual(@as(usize, 0), presized.ptr().len());
    try testing.expectEqual(@as(usize, 64), presized.ptr().buffer().cap);
    for (0..64) |i| {
        try presized.ptr().push(rt, Value.fromInt(@intCast(i)));
    }
    try testing.expectEqual(@as(usize, 64), presized.ptr().len());
    try testing.expectEqual(buf_before.raw(), presized.ptr().buf.raw());

    const empty = scope.hold(RArray, try RArray.builtinAryNewCapa(rt, Value.fromInt(0)));
    try testing.expectEqual(@as(usize, 0), empty.ptr().len());
    try testing.expectEqual(@as(usize, 0), empty.ptr().buffer().cap);
    try empty.ptr().push(rt, Value.fromInt(7));
    try testing.expectEqual(@as(usize, 1), empty.ptr().len());
    try testing.expectEqual(Value.fromInt(7), try empty.ptr().get(0));

    try testing.expectError(error.RubyException, RArray.builtinAryNewCapa(rt, Value.fromInt(-1)));
    try testing.expectError(error.RubyException, RArray.builtinAryNewCapa(rt, Value.fromInt((1 << 30) + 1)));

    const mapped = try vm.evalString(mem, "(0...100).to_a.map { |x| x * 2 }");
    try testing.expectEqual(@as(usize, 100), mapped.cast(RArray).len());
    try testing.expectEqual(@as(usize, 100), mapped.cast(RArray).buffer().cap);
}
