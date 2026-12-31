//! What `TracePoint` listens to. Only the interpreter's slower loop, which `VM.run` picks
//! while anything is being traced, looks for events, so calls and loops cost
//! nothing extra when nothing is traced. A loop that is already running changes over at its
//! next back edge. See `VM.traceStep`.

const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RArray = @import("array.zig").RArray;
const RISeq = @import("iseq.zig").RISeq;
const SymbolId = @import("symbol.zig").SymbolId;
const method_mod = @import("method.zig");
const RMethod = method_mod.RMethod;
const RBlock = method_mod.RBlock;
const RMethodObj = method_mod.RMethodObj;
const Compiler = @import("frontend/compiler.zig").Compiler;

/// The bits of `TracePoint::EVENTS`.
pub const Event = enum(u8) {
    line,
    class,
    end,
    call,
    @"return",
    c_call,
    c_return,
    raise,
    b_call,
    b_return,
    thread_begin,
    thread_end,
    script_compiled,

    pub fn bit(self: Event) u32 {
        return @as(u32, 1) << @intCast(@backingInt(self));
    }
};

/// The last line a frame reported and the instruction it was reported at, so that it
/// isn't reported again for every instruction on it.
pub const Progress = struct { fp: usize, pc: usize, line: i32 };

/// One execution context's part in tracing.
pub const State = struct {
    /// A trace block is running, which traces nothing itself.
    busy: bool = false,
    /// An exception was raised that `:raise` hasn't reported.
    raised: bool = false,
    /// The frame the event being reported is about, and where it is.
    fp: ?usize = null,
    line: i32 = 0,
    /// What `TracePoint`'s methods read. See `TracePoint.fire`.
    event: Value = .qnil,
    /// The method being called, for `c_call` and `c_return`.
    callee: Value = .qnil,
    /// One for each frame that has reported a line, while `epoch` is the runtime's.
    progress: std.ArrayList(Progress) = .empty,
    epoch: u32 = 0,
};

/// The lines of each file that start a statement, as `Coverage` sees them, or null for
/// code that wasn't read from a file.
pub const Lines = struct {
    by_path: std.AutoHashMapUnmanaged(SymbolId, ?std.DynamicBitSetUnmanaged) = .empty,

    pub fn deinit(self: *Lines, mem: std.mem.Allocator) void {
        var it = self.by_path.valueIterator();
        while (it.next()) |set| if (set.*) |*s| s.deinit(mem);
        self.by_path.deinit(mem);
    }

    /// Whether a statement may start on `line`. Without the source any line may.
    pub fn startsStatement(self: *Lines, rt: *Runtime, path: SymbolId, line: i32) Error!bool {
        const slot = try self.by_path.getOrPut(rt.mem, path);
        if (!slot.found_existing) {
            slot.value_ptr.* = null;
            slot.value_ptr.* = read(rt.mem, rt.id2name(path)) catch |err| switch (err) {
                error.OutOfMemory => {
                    _ = self.by_path.remove(path);
                    return error.OutOfMemory;
                },
                else => null,
            };
        }
        const set = slot.value_ptr.* orelse return true;
        return line >= 0 and line < set.bit_length and set.isSet(@intCast(line));
    }

    fn read(mem: std.mem.Allocator, path: []const u8) !?std.DynamicBitSetUnmanaged {
        var arena: std.heap.ArenaAllocator = .init(mem);
        defer arena.deinit();
        const alloc = arena.allocator();

        const fd = std.c.open(try alloc.dupeSentinel(u8, path, 0), .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
        if (fd < 0) return null;
        defer _ = std.c.close(fd);
        var code: std.ArrayList(u8) = .empty;
        var chunk: [8192]u8 = undefined;
        while (true) {
            const n = std.c.read(fd, &chunk, chunk.len);
            if (n < 0) return null;
            if (n == 0) break;
            try code.appendSlice(alloc, chunk[0..@intCast(n)]);
        }

        var message: ?[]const u8 = null;
        const lines = try Compiler.coverageLines(alloc, code.items, path, &message);
        const count = std.mem.countScalar(u8, code.items, '\n') + 2;
        var set: std.DynamicBitSetUnmanaged = try .initEmpty(mem, count);
        for (lines) |line| if (line > 0 and line < count) set.set(@intCast(line));
        return set;
    }
};

/// `Primitive.rb_trace_set(points, events)`: `points` are the enabled TracePoints, newest
/// first, and `events` every event that one of them is for.
pub fn builtinSet(rt: *Runtime, points: Value, events: Value) Error!Value {
    rt.trace_points = points;
    const wanted: u32 = @intCast(events.toInt());
    // What the last TracePoint for lines saw is out of date.
    if (wanted & ~rt.trace_events & Event.line.bit() != 0) rt.trace_epoch +%= 1;
    rt.trace_events = wanted;
    rt.updateWatched();
    return Value.qnil;
}

pub fn builtinPoints(rt: *Runtime) Error!Value {
    return rt.trace_points;
}

/// `Primitive.rb_trace_event`: the event being reported in this thread, or nil.
pub fn builtinEvent(rt: *Runtime) Error!Value {
    return rt.ec().trace.event;
}

pub fn builtinSetEvent(rt: *Runtime, event: Value) Error!Value {
    rt.ec().trace.event = event;
    return Value.qnil;
}

/// `Primitive.rb_trace_set_busy(flag)`: whether this thread traces nothing for now.
/// Answers what it was.
pub fn builtinSetBusy(rt: *Runtime, flag: Value) Error!Value {
    const state = &rt.ec().trace;
    defer state.busy = flag.isTruthy();
    return Value.fromBool(state.busy);
}

fn eventCode(rt: *Runtime) ?Value {
    return rt.vm.frameCode(rt.ec().trace.fp orelse return null);
}

/// `Primitive.rb_trace_code`: the instruction sequence the event happened in.
pub fn builtinCode(rt: *Runtime) Error!Value {
    return method_mod.codeIseq(eventCode(rt) orelse return Value.qnil);
}

pub fn builtinBinding(rt: *Runtime) Error!Value {
    const state = &rt.ec().trace;
    const fp = state.fp orelse return Value.qnil;
    return @import("eval.zig").traceBinding(rt, fp, state.line);
}

/// `Primitive.rb_trace_parameters`: those of the method or block the event is for.
pub fn builtinParameters(rt: *Runtime) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try RArray.init(rt, 0, rt.cArray));
    const callee = rt.ec().trace.callee;
    if (callee.isLayout(.method)) return RMethod.parameters(rt, callee);
    const code = eventCode(rt) orelse return out.get();
    const strict = code.isLayout(.method) or code.cast(RBlock).isLambda();
    try RMethod.pushIseqParams(rt, out.get(), method_mod.codeIseq(code), strict);
    return out.get();
}

/// `Primitive.rb_trace_target(target)`: the instruction sequences `enable(target:)` is
/// about, which are the method's or block's own and those of all the code in it. Nil if
/// `target` has none.
pub fn builtinTarget(rt: *Runtime, target: Value) Error!Value {
    var code = target;
    if (rt.isKindOf(code, rt.cMethod) or rt.isKindOf(code, rt.cUnboundMethod)) code = code.cast(RMethodObj).entry;
    if (code.isLayout(.method)) {
        const kind = code.cast(RMethod).body().kind;
        if (kind != .iseq and kind != .bmethod) return Value.qnil;
    } else if (!code.isLayout(.block)) return Value.qnil;

    const scope = rt.newScope();
    defer scope.release();
    const first = scope.holdRef(method_mod.codeIseq(code));
    const out = scope.hold(RArray, try RArray.init(rt, 1, rt.cArray));
    try out.ptr().push(rt, first.get());
    var i: usize = 0;
    while (i < out.ptr().slice().len) : (i += 1) {
        var child: usize = 0;
        while (true) : (child += 1) {
            const children = out.ptr().slice()[i].cast(RISeq).childSlice();
            if (child >= children.len) break;
            const iseq = children[child];
            if (iseq.isLayout(.iseq)) try out.ptr().push(rt, iseq);
        }
    }
    return out.get();
}

/// `Primitive.rb_trace_events(target, iseqs)`: the events that can happen in `iseqs`, which
/// are `target`'s.
pub fn builtinEvents(rt: *Runtime, target: Value, iseqs: Value) Error!Value {
    const method_events = Event.call.bit() | Event.@"return".bit();
    var events = Event.line.bit() | Event.c_call.bit() | Event.c_return.bit();
    // The body of a `define_method` is a block and a method both.
    if (!rt.isKindOf(target, rt.cProc)) events |= method_events;
    for (iseqs.cast(RArray).slice()) |v| {
        const iseq = v.cast(RISeq);
        events |= if (iseq.is_method)
            method_events
        else if (iseq.block_level > 0)
            Event.b_call.bit() | Event.b_return.bit()
        else
            Event.class.bit() | Event.end.bit();
    }
    return Value.fromInt(events);
}

/// `Primitive.rb_trace_line_p(iseqs, line)`: whether a statement in them starts there.
pub fn builtinLineP(rt: *Runtime, iseqs: Value, line: Value) Error!Value {
    const wanted = line.toInt();
    for (iseqs.cast(RArray).slice()) |v| {
        const iseq = v.cast(RISeq);
        for (0..iseq.insn_len) |pc| {
            const at = iseq.positionAt(pc) orelse continue;
            if (at.line == wanted) return Value.fromBool(try rt.trace_lines.startsStatement(rt, iseq.origin_path, at.line));
        }
    }
    return Value.qfalse;
}
