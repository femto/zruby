//! The counters behind `Coverage`. Code compiled while it is set up carries the address of
//! a counter for each line, so a file compiled at any other time pays nothing.

const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;

pub const Counter = std.atomic.Value(i64);

/// A line that isn't code.
const not_code: i64 = -1;

pub const File = struct {
    path: []const u8,
    counters: []Counter,

    fn create(mem: std.mem.Allocator, path: []const u8, line_count: usize) !*File {
        const file = try mem.create(File);
        errdefer mem.destroy(file);
        const owned = try mem.dupe(u8, path);
        errdefer mem.free(owned);
        const counters = try mem.alloc(Counter, line_count);
        for (counters) |*counter| counter.* = .init(not_code);
        file.* = .{ .path = owned, .counters = counters };
        return file;
    }

    fn destroy(self: *File, mem: std.mem.Allocator) void {
        mem.free(self.path);
        mem.free(self.counters);
        mem.destroy(self);
    }

    /// Marks `line`, counted from 1, as code that hasn't run. Null if it is outside the
    /// file, as an `eval` given a negative line can be.
    pub fn track(self: *File, line: i32) ?*Counter {
        if (line < 1 or line > self.counters.len) return null;
        const counter = &self.counters[@intCast(line - 1)];
        counter.store(0, .monotonic);
        return counter;
    }

    fn clear(self: *File) void {
        for (self.counters) |*counter| {
            if (counter.load(.monotonic) != not_code) counter.store(0, .monotonic);
        }
    }
};

pub const Coverage = struct {
    /// Read by every counted line, so outside the lock.
    counting: std.atomic.Value(bool) = .init(false),
    /// Whether to look at anything below when compiling.
    enabled: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    lines: bool = false,
    evals: bool = false,
    files: std.array_hash_map.String(*File) = .empty,
    /// Files no longer reported on. Compiled code still points at their counters.
    retired: std.ArrayList(*File) = .empty,

    pub fn deinit(self: *Coverage, mem: std.mem.Allocator) void {
        for (self.files.values()) |file| file.destroy(mem);
        self.files.deinit(mem);
        for (self.retired.items) |file| file.destroy(mem);
        self.retired.deinit(mem);
    }

    /// The counters for a file about to be compiled, or null if it isn't to be counted.
    /// Loading a path again starts it over, but an `eval` adds to what is there.
    pub fn fileFor(self: *Coverage, rt: *Runtime, path: []const u8, line_count: i64, kind: enum { file, eval }) !?*File {
        if (!self.enabled.load(.acquire)) return null;
        if (std.mem.startsWith(u8, path, "<internal:")) return null;
        self.lock.lockUncancelable(rt.io);
        defer self.lock.unlock(rt.io);
        if (!self.enabled.load(.acquire)) return null;

        if (kind == .eval) {
            if (!self.evals) return null;
            if (self.files.get(path)) |file| return if (self.lines) file else null;
            if (line_count < 0) return null;
        }

        try self.retired.ensureUnusedCapacity(rt.mem, 1);
        try self.files.ensureUnusedCapacity(rt.mem, 1);
        const file = try File.create(rt.mem, path, @intCast(line_count));
        const entry = self.files.getOrPutAssumeCapacity(file.path);
        if (entry.found_existing) {
            self.retired.appendAssumeCapacity(entry.value_ptr.*);
            // The old key is the retired file's.
            entry.key_ptr.* = file.path;
        }
        entry.value_ptr.* = file;
        return if (self.lines) file else null;
    }
};

/// `Primitive.rb_coverage_setup(lines, evals)`
pub fn builtinSetup(rt: *Runtime, lines: Value, evals: Value) Error!Value {
    const cov = &rt.shared.coverage;
    cov.lock.lockUncancelable(rt.io);
    defer cov.lock.unlock(rt.io);
    cov.lines = lines.isTruthy();
    cov.evals = evals.isTruthy();
    cov.enabled.store(true, .release);
    return .qnil;
}

/// `Primitive.rb_coverage_count(on)`: start or stop counting.
pub fn builtinCount(rt: *Runtime, on: Value) Error!Value {
    rt.shared.coverage.counting.store(on.isTruthy(), .monotonic);
    return .qnil;
}

/// `Primitive.rb_coverage_clear`: zero every counter.
pub fn builtinClear(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    cov.lock.lockUncancelable(rt.io);
    defer cov.lock.unlock(rt.io);
    for (cov.files.values()) |file| file.clear();
    return .qnil;
}

/// `Primitive.rb_coverage_teardown`: forget every file.
pub fn builtinTeardown(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    cov.lock.lockUncancelable(rt.io);
    defer cov.lock.unlock(rt.io);
    try cov.retired.ensureUnusedCapacity(rt.mem, cov.files.count());
    cov.counting.store(false, .monotonic);
    cov.enabled.store(false, .release);
    cov.retired.appendSliceAssumeCapacity(cov.files.values());
    cov.files.clearRetainingCapacity();
    return .qnil;
}

/// `Primitive.rb_coverage_lines`: a frozen Array of counts for each path.
pub fn builtinLines(rt: *Runtime) Error!Value {
    const cov = &rt.shared.coverage;
    // Allocating can wait for another Ractor to reach a safepoint, which one blocked on
    // the lock never would. A `File` outlives it, so only the list is copied under it.
    const files = blk: {
        cov.lock.lockUncancelable(rt.io);
        defer cov.lock.unlock(rt.io);
        break :blk try rt.mem.dupe(*File, cov.files.values());
    };
    defer rt.mem.free(files);

    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try RHash.init(rt, @intCast(@max(4, files.len)), rt.cHash));
    for (files) |file| {
        const inner = rt.newScope();
        defer inner.release();
        const path = inner.holdRef(try rt.newFrozenString(file.path));
        const counts = inner.holdRef(try rt.newArray(file.counters.len));
        for (file.counters) |*counter| {
            const n = counter.load(.monotonic);
            counts.get().cast(RArray).pushPresized(rt.heap, if (n == not_code) .qnil else Value.fromInt(n));
        }
        counts.get().freeze(rt);
        _ = try RHash.hashAset(rt, out.get(), path.get(), counts.get());
    }
    return out.get();
}

/// `Primitive.rb_coverage_stub(source, path)`: the lines `Coverage` would count.
pub fn builtinStub(rt: *Runtime, code: Value, path: Value) Error!Value {
    const Compiler = @import("frontend/compiler.zig").Compiler;
    var arena = std.heap.ArenaAllocator.init(rt.mem);
    defer arena.deinit();
    const mem = arena.allocator();
    const src = try mem.dupe(u8, code.cast(RString).slice());
    const name = try mem.dupe(u8, path.cast(RString).slice());
    var message: ?[]const u8 = null;
    const lines = Compiler.coverageLines(mem, src, name, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return rt.raiseWith(rt.eSyntaxError, message orelse "syntax error"),
    };
    const out = try rt.newArray(lines.len);
    for (lines) |line| out.cast(RArray).pushPresized(rt.heap, Value.fromInt(line));
    return out;
}

/// `Primitive.rb_coverage_line(counter)`: what the compiler puts before a counted line.
pub fn builtinLine(rt: *Runtime, counter: Value) Error!Value {
    if (rt.shared.coverage.counting.load(.monotonic)) {
        const ptr: *Counter = @ptrFromInt(@as(usize, @intCast(counter.toInt())));
        _ = ptr.fetchAdd(1, .monotonic);
    }
    return .qnil;
}
