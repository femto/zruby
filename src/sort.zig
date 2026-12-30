const std = @import("std");
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const ArrayBuffer = @import("array.zig").ArrayBuffer;
const RString = @import("string.zig").RString;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const SymbolId = @import("symbol.zig").SymbolId;
const compar = @import("compar.zig");
const handle = @import("handle.zig");

const min_gallop_init: usize = 7;
const max_pending_runs: usize = 85;

const Run = struct {
    base: usize,
    len: usize,
};

const FastKind = enum {
    none,
    fixnum,
    float,
    string,
    symbol,
};

fn computeMinRun(n_in: usize) usize {
    var n = n_in;
    var r: usize = 0;
    while (n >= 32) {
        r |= n & 1;
        n >>= 1;
    }
    return n + r;
}

fn matchesFastKind(comptime kind: FastKind, rt: *Runtime, v: Value) bool {
    return switch (kind) {
        .fixnum => v.isFixnum(),
        .symbol => v.isSymbol(),
        .string => v.isString() and v.header().class == rt.cString,
        .float => v.isFloat() and (!v.isHeapObject() or v.header().class == rt.cFloat) and !std.math.isNan(v.floatValue()),
        .none => unreachable,
    };
}

fn detectFastKind(rt: *Runtime, slice: []const Value) FastKind {
    if (rt.relaxed) return .none;
    inline for (.{ FastKind.fixnum, FastKind.string, FastKind.symbol, FastKind.float }) |kind| {
        if (matchesFastKind(kind, rt, slice[0])) {
            for (slice[1..]) |v| if (!matchesFastKind(kind, rt, v)) return .none;
            return kind;
        }
    }
    return .none;
}

fn copyToNewArray(rt: *Runtime, src_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const src = scope.hold(RArray, src_val);
    const n = src.ptr().len();
    const out = scope.hold(RArray, try RArray.init(rt, n, rt.cArray));
    const src_slice = src.ptr().slice();
    for (src_slice) |v| out.ptr().pushPresized(rt.heap, v);
    return out.get();
}

fn syncBarriers(rt: *Runtime, ary: *RArray) void {
    const buf_val = ary.buf;
    for (buf_val.cast(ArrayBuffer).slice()) |*slot| {
        rt.heap.writeRef(buf_val, slot, slot.*);
    }
}

/// `Primitive.rb_ary_sort(ary, block)`: return a new `Array` with `ary`'s elements
/// stably sorted using `block` (or `<=>` when `block` is nil).
pub fn primitiveArySort(rt: *Runtime, ary_in: Value, blk_in: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const blk = scope.holdRef(blk_in);
    const out = scope.hold(RArray, try copyToNewArray(rt, ary_in));
    const n = out.ptr().len();
    if (n <= 1) return out.get();

    if (blk.get().isNil()) {
        const items = out.ptr().slice();
        switch (detectFastKind(rt, items)) {
            .none => {},
            inline else => |kind| {
                try NativeTimsort(kind, false).sort(rt, items, &.{});
                syncBarriers(rt, out.ptr());
                return out.get();
            },
        }
    }

    const cmp_id = try rt.intern("<=>");
    var sorter = RubyTimsort(false){
        .rt = rt,
        .keys_h = out,
        .vals_h = out,
        .blk_h = blk,
        .cmp_id = cmp_id,
        .default_int_cmp = !rt.relaxed and blk.get().isNil(),
    };
    try sorter.sort(n);
    return out.get();
}

/// `Primitive.rb_ary_sort_by(keys, vals)`: return a new `Array` with `vals` stably
/// ordered by `keys` using `<=>`.
pub fn primitiveArySortBy(rt: *Runtime, keys_in: Value, vals_in: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const keys_arg = scope.hold(RArray, keys_in);
    const vals_arg = scope.hold(RArray, vals_in);
    const n = vals_arg.ptr().len();
    std.debug.assert(keys_arg.ptr().len() == n);

    const out = scope.hold(RArray, try copyToNewArray(rt, vals_arg.get()));
    if (n <= 1) return out.get();

    const keys = scope.hold(RArray, try copyToNewArray(rt, keys_arg.get()));
    const key_slice = keys.ptr().slice();
    const val_slice = out.ptr().slice();
    switch (detectFastKind(rt, key_slice)) {
        .none => {},
        inline else => |kind| {
            try NativeTimsort(kind, true).sort(rt, key_slice, val_slice);
            syncBarriers(rt, keys.ptr());
            syncBarriers(rt, out.ptr());
            return out.get();
        },
    }

    const cmp_id = try rt.intern("<=>");
    const nil_blk = scope.holdRef(Value.qnil);
    var sorter = RubyTimsort(true){
        .rt = rt,
        .keys_h = keys,
        .vals_h = out,
        .blk_h = nil_blk,
        .cmp_id = cmp_id,
        .default_int_cmp = !rt.relaxed,
    };
    try sorter.sort(n);
    return out.get();
}

/// Stable Timsort for homogeneous primitive slices. Never allocates on the Ruby heap
/// or invokes Ruby code, so no GC can run during the sort.
fn NativeTimsort(comptime kind: FastKind, comptime has_vals: bool) type {
    return struct {
        rt: *Runtime,
        keys: []Value,
        vals: []Value,
        tmp_keys: []Value = &.{},
        tmp_vals: []Value = &.{},
        runs: [max_pending_runs]Run = undefined,
        run_len: usize = 0,
        min_gallop: usize = min_gallop_init,

        const Self = @This();

        inline fn lessThan(self: *const Self, a: Value, b: Value) bool {
            return switch (kind) {
                .fixnum => a.toInt() < b.toInt(),
                .float => a.floatValue() < b.floatValue(),
                .string => std.mem.order(u8, a.cast(RString).slice(), b.cast(RString).slice()) == .lt,
                .symbol => std.mem.order(u8, self.rt.symName(a), self.rt.symName(b)) == .lt,
                .none => unreachable,
            };
        }

        fn sort(rt: *Runtime, keys: []Value, vals: []Value) Error!void {
            const n = keys.len;
            if (n < 2) return;
            var self: Self = .{ .rt = rt, .keys = keys, .vals = vals };
            defer {
                if (self.tmp_keys.len > 0) rt.mem.free(self.tmp_keys);
                if (has_vals and self.tmp_vals.len > 0) rt.mem.free(self.tmp_vals);
            }

            if (n < 32) {
                const init_run = self.countRunAndMakeAscending(0, n);
                self.binaryInsertionSort(0, n, init_run);
                return;
            }

            const min_run = computeMinRun(n);
            var lo: usize = 0;
            var remaining = n;
            while (remaining > 0) {
                var run = self.countRunAndMakeAscending(lo, n);
                if (run < min_run) {
                    const force = @min(remaining, min_run);
                    self.binaryInsertionSort(lo, lo + force, lo + run);
                    run = force;
                }
                self.runs[self.run_len] = .{ .base = lo, .len = run };
                self.run_len += 1;
                try self.mergeCollapse(rt.mem);
                lo += run;
                remaining -= run;
            }
            try self.mergeForceCollapse(rt.mem);
        }

        fn countRunAndMakeAscending(self: *Self, lo: usize, hi: usize) usize {
            var run_hi = lo + 1;
            if (run_hi == hi) return 1;
            if (self.lessThan(self.keys[run_hi], self.keys[lo])) {
                // Strictly descending: no two elements are equal, so reversing preserves stability.
                run_hi += 1;
                while (run_hi < hi and self.lessThan(self.keys[run_hi], self.keys[run_hi - 1])) {
                    run_hi += 1;
                }
                std.mem.reverse(Value, self.keys[lo..run_hi]);
                if (has_vals) std.mem.reverse(Value, self.vals[lo..run_hi]);
            } else {
                run_hi += 1;
                while (run_hi < hi and !self.lessThan(self.keys[run_hi], self.keys[run_hi - 1])) {
                    run_hi += 1;
                }
            }
            return run_hi - lo;
        }

        fn binaryInsertionSort(self: *Self, lo: usize, hi: usize, start_in: usize) void {
            const start = if (start_in == lo) lo + 1 else start_in;
            var i = start;
            while (i < hi) : (i += 1) {
                const pivot_k = self.keys[i];
                const pivot_v = if (has_vals) self.vals[i] else undefined;
                var left = lo;
                var right = i;
                while (left < right) {
                    const mid = left + (right - left) / 2;
                    if (self.lessThan(pivot_k, self.keys[mid])) {
                        right = mid;
                    } else {
                        left = mid + 1;
                    }
                }
                const count = i - left;
                if (count > 0) {
                    std.mem.copyBackwards(Value, self.keys[left + 1 .. left + 1 + count], self.keys[left .. left + count]);
                    if (has_vals) std.mem.copyBackwards(Value, self.vals[left + 1 .. left + 1 + count], self.vals[left .. left + count]);
                }
                self.keys[left] = pivot_k;
                if (has_vals) self.vals[left] = pivot_v;
            }
        }

        fn mergeCollapse(self: *Self, alloc: std.mem.Allocator) Error!void {
            while (self.run_len > 1) {
                var n = self.run_len - 2;
                if ((n > 0 and self.runs[n - 1].len <= self.runs[n].len + self.runs[n + 1].len) or
                    (n > 1 and self.runs[n - 2].len <= self.runs[n - 1].len + self.runs[n].len))
                {
                    if (self.runs[n - 1].len < self.runs[n + 1].len) n -= 1;
                    try self.mergeAt(alloc, n);
                } else if (self.runs[n].len <= self.runs[n + 1].len) {
                    try self.mergeAt(alloc, n);
                } else {
                    break;
                }
            }
        }

        fn mergeForceCollapse(self: *Self, alloc: std.mem.Allocator) Error!void {
            while (self.run_len > 1) {
                var n = self.run_len - 2;
                if (n > 0 and self.runs[n - 1].len < self.runs[n + 1].len) n -= 1;
                try self.mergeAt(alloc, n);
            }
        }

        fn ensureScratch(self: *Self, alloc: std.mem.Allocator, need: usize) Error!void {
            if (self.tmp_keys.len >= need) return;
            var cap = @max(need, 64);
            if (self.tmp_keys.len > 0) cap = @max(cap, self.tmp_keys.len * 2);
            cap = @min(cap, self.keys.len / 2 + 1);
            const new_k = alloc.alloc(Value, cap) catch return error.OutOfMemory;
            if (has_vals) {
                const new_v = alloc.alloc(Value, cap) catch {
                    alloc.free(new_k);
                    return error.OutOfMemory;
                };
                if (self.tmp_vals.len > 0) alloc.free(self.tmp_vals);
                self.tmp_vals = new_v;
            }
            if (self.tmp_keys.len > 0) alloc.free(self.tmp_keys);
            self.tmp_keys = new_k;
        }

        inline fn upperBound(self: *const Self, key: Value, slice: []const Value, lo_in: usize, hi_in: usize) usize {
            var lo = lo_in;
            var hi = hi_in;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.lessThan(key, slice[mid])) {
                    hi = mid;
                } else {
                    lo = mid + 1;
                }
            }
            return lo;
        }

        inline fn lowerBound(self: *const Self, key: Value, slice: []const Value, lo_in: usize, hi_in: usize) usize {
            var lo = lo_in;
            var hi = hi_in;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.lessThan(slice[mid], key)) {
                    lo = mid + 1;
                } else {
                    hi = mid;
                }
            }
            return lo;
        }

        /// First index `k` in `0..len` such that `key < slice[k]` (places `key` after ties).
        fn gallopRight(self: *const Self, key: Value, slice: []const Value, hint: usize) usize {
            if (self.lessThan(key, slice[hint])) {
                var last_ofs: usize = 0;
                var ofs: usize = 1;
                const max_ofs = hint + 1;
                while (ofs < max_ofs and self.lessThan(key, slice[hint - ofs])) {
                    last_ofs = ofs;
                    ofs = (ofs << 1) + 1;
                }
                const lo = if (ofs > hint) 0 else hint - ofs + 1;
                const hi = hint - last_ofs;
                return self.upperBound(key, slice, lo, hi);
            } else {
                var last_ofs: usize = 0;
                var ofs: usize = 1;
                const max_ofs = slice.len - hint;
                while (ofs < max_ofs and !self.lessThan(key, slice[hint + ofs])) {
                    last_ofs = ofs;
                    ofs = (ofs << 1) + 1;
                }
                const lo = hint + last_ofs + 1;
                const hi = hint + @min(ofs, max_ofs);
                return self.upperBound(key, slice, lo, hi);
            }
        }

        /// First index `k` in `0..len` such that `!(slice[k] < key)` (places `key` before ties).
        fn gallopLeft(self: *const Self, key: Value, slice: []const Value, hint: usize) usize {
            if (self.lessThan(slice[hint], key)) {
                var last_ofs: usize = 0;
                var ofs: usize = 1;
                const max_ofs = slice.len - hint;
                while (ofs < max_ofs and self.lessThan(slice[hint + ofs], key)) {
                    last_ofs = ofs;
                    ofs = (ofs << 1) + 1;
                }
                const lo = hint + last_ofs + 1;
                const hi = hint + @min(ofs, max_ofs);
                return self.lowerBound(key, slice, lo, hi);
            } else {
                var last_ofs: usize = 0;
                var ofs: usize = 1;
                const max_ofs = hint + 1;
                while (ofs < max_ofs and !self.lessThan(slice[hint - ofs], key)) {
                    last_ofs = ofs;
                    ofs = (ofs << 1) + 1;
                }
                const lo = if (ofs > hint) 0 else hint - ofs + 1;
                const hi = hint - last_ofs;
                return self.lowerBound(key, slice, lo, hi);
            }
        }

        fn mergeAt(self: *Self, alloc: std.mem.Allocator, i: usize) Error!void {
            var base1 = self.runs[i].base;
            var len1 = self.runs[i].len;
            const base2 = self.runs[i + 1].base;
            var len2 = self.runs[i + 1].len;

            self.runs[i].len = len1 + len2;
            if (i + 3 == self.run_len) {
                self.runs[i + 1] = self.runs[i + 2];
            }
            self.run_len -= 1;

            // Trim prefix of run1 that is already <= run2[0].
            const k = self.gallopRight(self.keys[base2], self.keys[base1 .. base1 + len1], 0);
            base1 += k;
            len1 -= k;
            if (len1 == 0) return;

            // Trim suffix of run2 that is already >= run1[len1 - 1].
            len2 = self.gallopLeft(self.keys[base1 + len1 - 1], self.keys[base2 .. base2 + len2], len2 - 1);
            if (len2 == 0) return;

            if (len1 <= len2) {
                try self.mergeLo(alloc, base1, len1, base2, len2);
            } else {
                try self.mergeHi(alloc, base1, len1, base2, len2);
            }
        }

        fn mergeLo(self: *Self, alloc: std.mem.Allocator, base1: usize, len1_in: usize, base2: usize, len2_in: usize) Error!void {
            try self.ensureScratch(alloc, len1_in);
            const tmp_k = self.tmp_keys[0..len1_in];
            @memcpy(tmp_k, self.keys[base1 .. base1 + len1_in]);
            const tmp_v = if (has_vals) self.tmp_vals[0..len1_in] else undefined;
            if (has_vals) @memcpy(tmp_v, self.vals[base1 .. base1 + len1_in]);

            var cursor1: usize = 0;
            var cursor2: usize = base2;
            var dest: usize = base1;
            var len1 = len1_in;
            var len2 = len2_in;

            // First element of run2 is strictly smaller than run1[0] after trimming.
            self.keys[dest] = self.keys[cursor2];
            if (has_vals) self.vals[dest] = self.vals[cursor2];
            dest += 1;
            cursor2 += 1;
            len2 -= 1;
            if (len2 == 0) {
                @memcpy(self.keys[dest .. dest + len1], tmp_k[cursor1 .. cursor1 + len1]);
                if (has_vals) @memcpy(self.vals[dest .. dest + len1], tmp_v[cursor1 .. cursor1 + len1]);
                return;
            }
            if (len1 == 1) {
                std.mem.copyForwards(Value, self.keys[dest .. dest + len2], self.keys[cursor2 .. cursor2 + len2]);
                if (has_vals) std.mem.copyForwards(Value, self.vals[dest .. dest + len2], self.vals[cursor2 .. cursor2 + len2]);
                self.keys[dest + len2] = tmp_k[cursor1];
                if (has_vals) self.vals[dest + len2] = tmp_v[cursor1];
                return;
            }

            var min_gallop = self.min_gallop;
            outer: while (true) {
                var count1: usize = 0;
                var count2: usize = 0;
                while (true) {
                    if (self.lessThan(self.keys[cursor2], tmp_k[cursor1])) {
                        self.keys[dest] = self.keys[cursor2];
                        if (has_vals) self.vals[dest] = self.vals[cursor2];
                        dest += 1;
                        cursor2 += 1;
                        len2 -= 1;
                        count2 += 1;
                        count1 = 0;
                        if (len2 == 0) break :outer;
                    } else {
                        self.keys[dest] = tmp_k[cursor1];
                        if (has_vals) self.vals[dest] = tmp_v[cursor1];
                        dest += 1;
                        cursor1 += 1;
                        len1 -= 1;
                        count1 += 1;
                        count2 = 0;
                        if (len1 == 1) break :outer;
                    }
                    if ((count1 | count2) >= min_gallop) break;
                }

                while (true) {
                    count1 = self.gallopRight(self.keys[cursor2], tmp_k[cursor1 .. cursor1 + len1], 0);
                    if (count1 != 0) {
                        @memcpy(self.keys[dest .. dest + count1], tmp_k[cursor1 .. cursor1 + count1]);
                        if (has_vals) @memcpy(self.vals[dest .. dest + count1], tmp_v[cursor1 .. cursor1 + count1]);
                        dest += count1;
                        cursor1 += count1;
                        len1 -= count1;
                        if (len1 <= 1) break :outer;
                    }
                    self.keys[dest] = self.keys[cursor2];
                    if (has_vals) self.vals[dest] = self.vals[cursor2];
                    dest += 1;
                    cursor2 += 1;
                    len2 -= 1;
                    if (len2 == 0) break :outer;

                    count2 = self.gallopLeft(tmp_k[cursor1], self.keys[cursor2 .. cursor2 + len2], 0);
                    if (count2 != 0) {
                        std.mem.copyForwards(Value, self.keys[dest .. dest + count2], self.keys[cursor2 .. cursor2 + count2]);
                        if (has_vals) std.mem.copyForwards(Value, self.vals[dest .. dest + count2], self.vals[cursor2 .. cursor2 + count2]);
                        dest += count2;
                        cursor2 += count2;
                        len2 -= count2;
                        if (len2 == 0) break :outer;
                    }
                    self.keys[dest] = tmp_k[cursor1];
                    if (has_vals) self.vals[dest] = tmp_v[cursor1];
                    dest += 1;
                    cursor1 += 1;
                    len1 -= 1;
                    if (len1 == 1) break :outer;

                    if (min_gallop > 1) min_gallop -= 1;
                    if (count1 < min_gallop_init and count2 < min_gallop_init) break;
                }
                min_gallop += 2;
            }
            self.min_gallop = @max(min_gallop, 1);

            if (len1 == 1) {
                std.mem.copyForwards(Value, self.keys[dest .. dest + len2], self.keys[cursor2 .. cursor2 + len2]);
                if (has_vals) std.mem.copyForwards(Value, self.vals[dest .. dest + len2], self.vals[cursor2 .. cursor2 + len2]);
                self.keys[dest + len2] = tmp_k[cursor1];
                if (has_vals) self.vals[dest + len2] = tmp_v[cursor1];
            } else if (len1 > 0) {
                @memcpy(self.keys[dest .. dest + len1], tmp_k[cursor1 .. cursor1 + len1]);
                if (has_vals) @memcpy(self.vals[dest .. dest + len1], tmp_v[cursor1 .. cursor1 + len1]);
            }
        }

        fn mergeHi(self: *Self, alloc: std.mem.Allocator, base1: usize, len1_in: usize, base2: usize, len2_in: usize) Error!void {
            try self.ensureScratch(alloc, len2_in);
            const tmp_k = self.tmp_keys[0..len2_in];
            @memcpy(tmp_k, self.keys[base2 .. base2 + len2_in]);
            const tmp_v = if (has_vals) self.tmp_vals[0..len2_in] else undefined;
            if (has_vals) @memcpy(tmp_v, self.vals[base2 .. base2 + len2_in]);

            var cursor1: usize = base1 + len1_in - 1;
            var cursor2: usize = len2_in - 1;
            var dest: usize = base2 + len2_in - 1;
            var len1 = len1_in;
            var len2 = len2_in;

            // Last element of run1 is strictly larger than run2[len2 - 1] after trimming.
            self.keys[dest] = self.keys[cursor1];
            if (has_vals) self.vals[dest] = self.vals[cursor1];
            dest -= 1;
            len1 -= 1;
            if (len1 == 0) {
                @memcpy(self.keys[dest + 1 - len2 .. dest + 1], tmp_k[0..len2]);
                if (has_vals) @memcpy(self.vals[dest + 1 - len2 .. dest + 1], tmp_v[0..len2]);
                return;
            }
            cursor1 -= 1;
            if (len2 == 1) {
                const dst_start = dest + 1 - len1;
                std.mem.copyBackwards(Value, self.keys[dst_start .. dst_start + len1], self.keys[base1 .. base1 + len1]);
                if (has_vals) std.mem.copyBackwards(Value, self.vals[dst_start .. dst_start + len1], self.vals[base1 .. base1 + len1]);
                self.keys[dst_start - 1] = tmp_k[0];
                if (has_vals) self.vals[dst_start - 1] = tmp_v[0];
                return;
            }

            var min_gallop = self.min_gallop;
            outer: while (true) {
                var count1: usize = 0;
                var count2: usize = 0;
                while (true) {
                    if (self.lessThan(tmp_k[cursor2], self.keys[cursor1])) {
                        self.keys[dest] = self.keys[cursor1];
                        if (has_vals) self.vals[dest] = self.vals[cursor1];
                        dest -= 1;
                        len1 -= 1;
                        count1 += 1;
                        count2 = 0;
                        if (len1 == 0) break :outer;
                        cursor1 -= 1;
                    } else {
                        self.keys[dest] = tmp_k[cursor2];
                        if (has_vals) self.vals[dest] = tmp_v[cursor2];
                        dest -= 1;
                        len2 -= 1;
                        count2 += 1;
                        count1 = 0;
                        if (len2 == 1) break :outer;
                        cursor2 -= 1;
                    }
                    if ((count1 | count2) >= min_gallop) break;
                }

                while (true) {
                    const g1 = self.gallopRight(tmp_k[cursor2], self.keys[base1 .. base1 + len1], len1 - 1);
                    count1 = len1 - g1;
                    if (count1 != 0) {
                        const dst_start = dest + 1 - count1;
                        std.mem.copyBackwards(Value, self.keys[dst_start .. dst_start + count1], self.keys[base1 + g1 .. base1 + len1]);
                        if (has_vals) std.mem.copyBackwards(Value, self.vals[dst_start .. dst_start + count1], self.vals[base1 + g1 .. base1 + len1]);
                        dest -= count1;
                        len1 -= count1;
                        if (len1 == 0) break :outer;
                        cursor1 = base1 + len1 - 1;
                    }
                    self.keys[dest] = tmp_k[cursor2];
                    if (has_vals) self.vals[dest] = tmp_v[cursor2];
                    dest -= 1;
                    len2 -= 1;
                    if (len2 == 1) break :outer;
                    cursor2 -= 1;

                    const g2 = self.gallopLeft(self.keys[cursor1], tmp_k[0..len2], len2 - 1);
                    count2 = len2 - g2;
                    if (count2 != 0) {
                        const dst_start = dest + 1 - count2;
                        @memcpy(self.keys[dst_start .. dst_start + count2], tmp_k[g2..len2]);
                        if (has_vals) @memcpy(self.vals[dst_start .. dst_start + count2], tmp_v[g2..len2]);
                        dest -= count2;
                        len2 -= count2;
                        if (len2 <= 1) break :outer;
                        cursor2 = len2 - 1;
                    }
                    self.keys[dest] = self.keys[cursor1];
                    if (has_vals) self.vals[dest] = self.vals[cursor1];
                    dest -= 1;
                    len1 -= 1;
                    if (len1 == 0) break :outer;
                    cursor1 -= 1;

                    if (min_gallop > 1) min_gallop -= 1;
                    if (count1 < min_gallop_init and count2 < min_gallop_init) break;
                }
                min_gallop += 2;
            }
            self.min_gallop = @max(min_gallop, 1);

            if (len2 == 1) {
                const dst_start = dest + 1 - len1;
                std.mem.copyBackwards(Value, self.keys[dst_start .. dst_start + len1], self.keys[base1 .. base1 + len1]);
                if (has_vals) std.mem.copyBackwards(Value, self.vals[dst_start .. dst_start + len1], self.vals[base1 .. base1 + len1]);
                self.keys[dst_start - 1] = tmp_k[0];
                if (has_vals) self.vals[dst_start - 1] = tmp_v[0];
            } else if (len2 > 0) {
                @memcpy(self.keys[dest + 1 - len2 .. dest + 1], tmp_k[0..len2]);
                if (has_vals) @memcpy(self.vals[dest + 1 - len2 .. dest + 1], tmp_v[0..len2]);
            }
        }
    };
}

/// Stable Timsort for general Ruby comparators (`<=>` or block). Every live `Value`
/// stays rooted inside `keys_h`, `vals_h`, or a heap-allocated `ArrayBuffer` scratch
/// across comparisons so GC (including `-Dgc-stress`) can move objects freely.
fn RubyTimsort(comptime has_vals: bool) type {
    return struct {
        rt: *Runtime,
        keys_h: handle.Local(RArray),
        vals_h: handle.Local(RArray),
        blk_h: handle.Ref,
        cmp_id: SymbolId,
        default_int_cmp: bool,
        runs: [max_pending_runs]Run = undefined,
        run_len: usize = 0,

        const Self = @This();

        fn cmp(self: *Self, a_in: Value, b_in: Value) Error!i8 {
            if (self.default_int_cmp and a_in.isFixnum() and b_in.isFixnum()) {
                const ai = a_in.toInt();
                const bi = b_in.toInt();
                return if (ai < bi) -1 else if (ai > bi) 1 else 0;
            }
            const scope = self.rt.newScope();
            defer scope.release();
            const a = scope.holdRef(a_in);
            const b = scope.holdRef(b_in);
            const res = if (!self.blk_h.get().isNil())
                try self.rt.vm.callBlock(self.blk_h.get(), &.{ a.get(), b.get() })
            else
                try self.rt.dispatch(self.cmp_id, a.get(), &.{b.get()});
            if (res.isFixnum()) return @intCast(std.math.sign(res.toInt()));
            if (res.isNil()) return compar.cmperr(self.rt, a.get(), b.get());
            const c = try compar.builtinCmpint(self.rt, res, a.get(), b.get());
            return @intCast(c.toInt());
        }

        inline fn keyAt(self: *const Self, idx: usize) Value {
            return self.keys_h.ptr().slice()[idx];
        }

        inline fn setKey(self: *const Self, idx: usize, v: Value) void {
            const buf_val = self.keys_h.ptr().buf;
            self.rt.heap.writeRef(buf_val, &buf_val.cast(ArrayBuffer).slice()[idx], v);
        }

        inline fn valAt(self: *const Self, idx: usize) Value {
            return self.vals_h.ptr().slice()[idx];
        }

        inline fn setVal(self: *const Self, idx: usize, v: Value) void {
            const buf_val = self.vals_h.ptr().buf;
            self.rt.heap.writeRef(buf_val, &buf_val.cast(ArrayBuffer).slice()[idx], v);
        }

        fn sort(self: *Self, n: usize) Error!void {
            if (n < 2) return;
            const scope = self.rt.newScope();
            defer scope.release();
            var tmp_k = scope.hold(ArrayBuffer, try ArrayBuffer.init(self.rt, 0));
            var tmp_v = if (has_vals) scope.hold(ArrayBuffer, try ArrayBuffer.init(self.rt, 0)) else tmp_k;

            if (n < 32) {
                const init_run = try self.countRunAndMakeAscending(0, n);
                try self.binaryInsertionSort(0, n, init_run);
                return;
            }

            const min_run = computeMinRun(n);
            var lo: usize = 0;
            var remaining = n;
            while (remaining > 0) {
                var run = try self.countRunAndMakeAscending(lo, n);
                if (run < min_run) {
                    const force = @min(remaining, min_run);
                    try self.binaryInsertionSort(lo, lo + force, lo + run);
                    run = force;
                }
                self.runs[self.run_len] = .{ .base = lo, .len = run };
                self.run_len += 1;
                try self.mergeCollapse(&tmp_k, &tmp_v);
                lo += run;
                remaining -= run;
            }
            try self.mergeForceCollapse(&tmp_k, &tmp_v);
        }

        fn countRunAndMakeAscending(self: *Self, lo: usize, hi: usize) Error!usize {
            var run_hi = lo + 1;
            if (run_hi == hi) return 1;
            if ((try self.cmp(self.keyAt(lo), self.keyAt(run_hi))) > 0) {
                // Strictly descending: reversing never swaps equal elements.
                run_hi += 1;
                while (run_hi < hi and (try self.cmp(self.keyAt(run_hi - 1), self.keyAt(run_hi))) > 0) {
                    run_hi += 1;
                }
                var l = lo;
                var r = run_hi - 1;
                while (l < r) : ({
                    l += 1;
                    r -= 1;
                }) {
                    const tk = self.keyAt(l);
                    self.setKey(l, self.keyAt(r));
                    self.setKey(r, tk);
                    if (has_vals) {
                        const tv = self.valAt(l);
                        self.setVal(l, self.valAt(r));
                        self.setVal(r, tv);
                    }
                }
            } else {
                run_hi += 1;
                while (run_hi < hi and (try self.cmp(self.keyAt(run_hi - 1), self.keyAt(run_hi))) <= 0) {
                    run_hi += 1;
                }
            }
            return run_hi - lo;
        }

        fn binaryInsertionSort(self: *Self, lo: usize, hi: usize, start_in: usize) Error!void {
            const scope = self.rt.newScope();
            defer scope.release();
            const pivot_k = scope.holdRef(Value.qnil);
            const pivot_v = scope.holdRef(Value.qnil);

            const start = if (start_in == lo) lo + 1 else start_in;
            var i = start;
            while (i < hi) : (i += 1) {
                pivot_k.set(self.keyAt(i));
                if (has_vals) pivot_v.set(self.valAt(i));
                var left = lo;
                var right = i;
                while (left < right) {
                    const mid = left + (right - left) / 2;
                    if ((try self.cmp(self.keyAt(mid), pivot_k.get())) > 0) {
                        right = mid;
                    } else {
                        left = mid + 1;
                    }
                }
                const count = i - left;
                if (count > 0) {
                    var j = count;
                    while (j > 0) : (j -= 1) {
                        self.setKey(left + j, self.keyAt(left + j - 1));
                        if (has_vals) self.setVal(left + j, self.valAt(left + j - 1));
                    }
                }
                self.setKey(left, pivot_k.get());
                if (has_vals) self.setVal(left, pivot_v.get());
            }
        }

        const BufHandle = handle.Local(ArrayBuffer);

        fn ensureScratch(self: *Self, tmp_k: *BufHandle, tmp_v: *BufHandle, need: usize) Error!void {
            if (tmp_k.ptr().cap >= need) return;
            const cap = @max(need, 64);
            tmp_k.set(try ArrayBuffer.init(self.rt, cap));
            if (has_vals) tmp_v.set(try ArrayBuffer.init(self.rt, cap));
        }

        fn mergeCollapse(self: *Self, tmp_k: *BufHandle, tmp_v: *BufHandle) Error!void {
            while (self.run_len > 1) {
                var n = self.run_len - 2;
                if ((n > 0 and self.runs[n - 1].len <= self.runs[n].len + self.runs[n + 1].len) or
                    (n > 1 and self.runs[n - 2].len <= self.runs[n - 1].len + self.runs[n].len))
                {
                    if (self.runs[n - 1].len < self.runs[n + 1].len) n -= 1;
                    try self.mergeAt(tmp_k, tmp_v, n);
                } else if (self.runs[n].len <= self.runs[n + 1].len) {
                    try self.mergeAt(tmp_k, tmp_v, n);
                } else {
                    break;
                }
            }
        }

        fn mergeForceCollapse(self: *Self, tmp_k: *BufHandle, tmp_v: *BufHandle) Error!void {
            while (self.run_len > 1) {
                var n = self.run_len - 2;
                if (n > 0 and self.runs[n - 1].len < self.runs[n + 1].len) n -= 1;
                try self.mergeAt(tmp_k, tmp_v, n);
            }
        }

        fn mergeAt(self: *Self, tmp_k: *BufHandle, tmp_v: *BufHandle, i: usize) Error!void {
            const base1 = self.runs[i].base;
            const len1 = self.runs[i].len;
            const base2 = self.runs[i + 1].base;
            const len2 = self.runs[i + 1].len;

            self.runs[i].len = len1 + len2;
            if (i + 3 == self.run_len) {
                self.runs[i + 1] = self.runs[i + 2];
            }
            self.run_len -= 1;

            // Fast check: if already ordered at the boundary, skip merging.
            if ((try self.cmp(self.keyAt(base1 + len1 - 1), self.keyAt(base2))) <= 0) return;

            if (len1 <= len2) {
                try self.mergeLo(tmp_k, tmp_v, base1, len1, base2, len2);
            } else {
                try self.mergeHi(tmp_k, tmp_v, base1, len1, base2, len2);
            }
        }

        fn mergeLo(self: *Self, tmp_k: *BufHandle, tmp_v: *BufHandle, base1: usize, len1_in: usize, base2: usize, len2_in: usize) Error!void {
            try self.ensureScratch(tmp_k, tmp_v, len1_in);
            const tk = tmp_k.ptr();
            tk.start = 0;
            tk.len = 0;
            for (self.keys_h.ptr().slice()[base1 .. base1 + len1_in]) |v| tk.push(self.rt.heap, v);
            if (has_vals) {
                const tv = tmp_v.ptr();
                tv.start = 0;
                tv.len = 0;
                for (self.vals_h.ptr().slice()[base1 .. base1 + len1_in]) |v| tv.push(self.rt.heap, v);
            }
            defer {
                tmp_k.ptr().len = 0;
                if (has_vals) tmp_v.ptr().len = 0;
            }

            var cursor1: usize = 0;
            var cursor2: usize = base2;
            var dest: usize = base1;
            var len1 = len1_in;
            var len2 = len2_in;

            while (len1 > 0 and len2 > 0) {
                if ((try self.cmp(tmp_k.ptr().slice()[cursor1], self.keyAt(cursor2))) > 0) {
                    self.setKey(dest, self.keyAt(cursor2));
                    if (has_vals) self.setVal(dest, self.valAt(cursor2));
                    cursor2 += 1;
                    len2 -= 1;
                } else {
                    self.setKey(dest, tmp_k.ptr().slice()[cursor1]);
                    if (has_vals) self.setVal(dest, tmp_v.ptr().slice()[cursor1]);
                    cursor1 += 1;
                    len1 -= 1;
                }
                dest += 1;
            }

            while (len1 > 0) : ({
                cursor1 += 1;
                dest += 1;
                len1 -= 1;
            }) {
                self.setKey(dest, tmp_k.ptr().slice()[cursor1]);
                if (has_vals) self.setVal(dest, tmp_v.ptr().slice()[cursor1]);
            }
        }

        fn mergeHi(self: *Self, tmp_k: *BufHandle, tmp_v: *BufHandle, base1: usize, len1_in: usize, base2: usize, len2_in: usize) Error!void {
            try self.ensureScratch(tmp_k, tmp_v, len2_in);
            const tk = tmp_k.ptr();
            tk.start = 0;
            tk.len = 0;
            for (self.keys_h.ptr().slice()[base2 .. base2 + len2_in]) |v| tk.push(self.rt.heap, v);
            if (has_vals) {
                const tv = tmp_v.ptr();
                tv.start = 0;
                tv.len = 0;
                for (self.vals_h.ptr().slice()[base2 .. base2 + len2_in]) |v| tv.push(self.rt.heap, v);
            }
            defer {
                tmp_k.ptr().len = 0;
                if (has_vals) tmp_v.ptr().len = 0;
            }

            var cursor1: usize = base1 + len1_in;
            var cursor2: usize = len2_in;
            var dest: usize = base2 + len2_in;

            while (cursor1 > base1 and cursor2 > 0) {
                dest -= 1;
                if ((try self.cmp(self.keyAt(cursor1 - 1), tmp_k.ptr().slice()[cursor2 - 1])) > 0) {
                    cursor1 -= 1;
                    self.setKey(dest, self.keyAt(cursor1));
                    if (has_vals) self.setVal(dest, self.valAt(cursor1));
                } else {
                    cursor2 -= 1;
                    self.setKey(dest, tmp_k.ptr().slice()[cursor2]);
                    if (has_vals) self.setVal(dest, tmp_v.ptr().slice()[cursor2]);
                }
            }

            while (cursor2 > 0) {
                cursor2 -= 1;
                dest -= 1;
                self.setKey(dest, tmp_k.ptr().slice()[cursor2]);
                if (has_vals) self.setVal(dest, tmp_v.ptr().slice()[cursor2]);
            }
        }
    };
}
