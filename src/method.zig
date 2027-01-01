const std = @import("std");
const Value = @import("value.zig").Value;
const object = @import("object.zig");
const ObjectHeader = object.ObjectHeader;
const Heap = @import("heap.zig").Heap;
const SymbolId = @import("symbol.zig").SymbolId;
const RISeq = @import("iseq.zig").RISeq;
const RClass = @import("class.zig").RClass;
const signature = @import("signature");
const Signature = signature.Signature;
const builtin_rows = @import("rbs_signatures").signatures;
const RArray = @import("array.zig").RArray;
const Arity = @import("frontend/function.zig").Arity;
const Lock = @import("frontend/function.zig").Lock;
const IdentityHash = @import("hash.zig").IdentityHash;
const IdTable = @import("id_table.zig").IdTable;

const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const coverage = @import("coverage.zig");
const Error = runtime.Error;

/// A method *body*: either a native (Zig) function or a compiled `RISeq`, plus its
/// arity. The function pointer is kept as a `usize` so this file need not name the
/// `Runtime`-typed signature (which would import-cycle); the caller that invokes it —
/// `Runtime.dispatch` — casts it back. Classless.
///
/// One layout for both kinds rather than two, because everything that finds a method
/// finds it the same way — one walk up `super` reading one method table — and only
/// the last step differs. A second layout would double that walk's switch for two
/// unused words per native method.
/// A method's RBS signatures: a user method's `#:` lines, read when asked for.
pub const RMethodType = struct {
    header: ObjectHeader,
    /// Where the types' names resolve.
    cref: Value,
    /// Each overload's RBS as a frozen String, in an Array.
    texts: Value,

    pub fn init(rt: *Runtime, cref: Value, texts: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cr = scope.holdRef(cref);
        const t = scope.holdRef(texts);

        const words = try rt.heap.allocCell(@sizeOf(RMethodType));
        const mt: *RMethodType = @ptrCast(words.ptr);
        mt.* = .{
            .header = .{ .bits = .{ .layout = .method_type } },
            .cref = cr.get(),
            .texts = t.get(),
        };
        return Value.fromHeapPtr(mt);
    }

    /// Each overload, in the order written. One that doesn't parse is left out, which
    /// the compiler has already warned about.
    pub fn signatures(self: *const RMethodType, gpa: std.mem.Allocator, class: []const u8, method: []const u8) error{OutOfMemory}![]const Signature {
        var out: std.ArrayList(Signature) = .empty;
        for (self.texts.cast(RArray).slice()) |t| {
            const text = try gpa.dupeSentinel(u8, t.cast(RString).slice(), 0);
            const sig = signature.parse(gpa, class, method, text) catch |err| switch (err) {
                error.BadFrozen => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            if (sig) |s| try out.append(gpa, s);
        }
        return out.items;
    }
};

/// A builtin's overloads as `RMethodDef.method_type` holds them: its rows in
/// `rbs_signatures`, packed into a Fixnum as `start << 16 | count`.
pub fn builtinSignatures(key: signature.Key) ?Value {
    const start, const end = std.sort.equalRange(Signature, &builtin_rows, key, orderKey);
    if (start == end) return null;
    return Value.fromInt(@intCast((start << 16) | (end - start)));
}

fn orderKey(key: signature.Key, row: Signature) std.math.Order {
    return key.order(row.key());
}

pub const RMethodDef = struct {
    /// Which member of `code` is the live one.
    /// The .block_given? one is so we can implement block_given?
    /// `.block_call` is `Proc#call`: the `.call` opcode enters the receiver block's
    /// iseq directly, the same in-loop frame setup an `.iseq` call gets, so a lambda
    /// call costs no native re-entry.
    /// `.send` is `Kernel#send`/`__send__`: pure delegation, so the `.call` opcode drops
    /// the leading method-name argument and re-dispatches to the named method inline,
    /// with no native call.
    /// `.ivar_get` is an `attr_reader`: the body is the ivar's name, and the `.call`
    /// opcode reads the slot out of the receiver rather than entering anything.
    /// `.ivar_set` is an `attr_writer`, the same in reverse. It pushes no frame either,
    /// so a frozen receiver raises into the calling frame — which is where CRuby's
    /// backtrace puts it too.
    /// `.struct_aref` and `.struct_aset` are a struct member's reader and writer: the
    /// body is the member's index, and the `.call` opcode indexes the values directly.
    /// `.binding` is `Kernel#binding`
    /// `.method_call` is `Method#call`: the call goes on to the bound entry with the
    /// arguments, keywords and block as the site passed them.
    /// `.bind_call` is `UnboundMethod#bind_call`: like `.method_call`, but the first
    /// argument is dropped and becomes the receiver.
    pub const Kind = enum(u8) {
        native,
        iseq,
        bmethod,
        block_given,
        block_call,
        zsuper,
        send,
        public_send,
        method_call,
        bind_call,
        missing,
        ivar_get,
        ivar_set,
        binding,
        struct_aref,
        struct_aset,
        cext,
    };

    pub const Code = bitpack union {
        iseq: Value,
        func: usize,
        ivar: bitpack struct(u64) { id: SymbolId, _pad: u32 = 0 },
        index: u64,
        none: u64,
    };

    pub const LeafKind = enum(u4) {
        none,
        constant,
        self_,
        param,
    };

    pub const Leaf = bitpack struct(u8) {
        kind: LeafKind = .none,
        param: u4 = 0,
    };

    header: ObjectHeader,
    code: Code,
    /// `.iseq`: the lexical scope the `def` was written in, captured here because a
    /// method's cref is fixed at definition time and its body has to resolve constants
    /// through it on every later call. `qnil` for every other kind.
    cref: Value,
    ep: Value,
    block: Value,
    /// An `RMethodType`, a builtin's rows from `builtinSignatures`, or absent.
    method_type: Value = Value.absent,
    /// Where the body was originally defined, so aliases keep its owner in backtraces.
    original_owner: Value = Value.qnil,
    /// An Array of `RMethod`s, the `# @overload` bodies `overloadFor` picks from, or
    /// absent. None is in a method table. Replaced whole, never changed in place.
    overloads: Value = Value.absent,
    /// Cached return value for `.constant` leaf methods; traced when a heap object.
    leaf_val: Value = Value.absent,
    /// Inline shape cache (`IvarCache.EntryMeta`) for `.ivar_get` (`attr_reader`).
    ivar_cache: u64 = 0,
    _arity: i32,
    original_id: SymbolId,
    kind: Kind,
    leaf: Leaf = .{},
    leaf_min: u8 = 0,
    leaf_max: u8 = 0,
    defined_ractor: u32 = any_ractor,

    comptime {
        std.debug.assert(@offsetOf(RMethodDef, "header") == 0);
    }

    pub const any_ractor = std.math.maxInt(u32);

    /// Each declared overload, in the order written.
    pub fn signatures(self: *const RMethodDef, gpa: std.mem.Allocator) error{OutOfMemory}![]const Signature {
        const mt = self.method_type;
        if (mt.isFixnum()) {
            const rows: usize = @intCast(mt.toInt());
            return builtin_rows[rows >> 16 ..][0 .. rows & 0xffff];
        }
        if (mt.isHeapObject()) return mt.cast(RMethodType).signatures(gpa, "", "");
        return &.{};
    }

    pub fn iseq(self: *const RMethodDef) Value {
        std.debug.assert(self.kind == .iseq or self.kind == .bmethod);
        return self.code.iseq;
    }

    pub fn func(self: *const RMethodDef) usize {
        std.debug.assert(self.kind == .native);
        return self.code.func;
    }

    pub fn ivar(self: *const RMethodDef) SymbolId {
        std.debug.assert(self.kind == .ivar_get or self.kind == .ivar_set);
        return self.code.ivar.id;
    }

    pub fn structIndex(self: *const RMethodDef) usize {
        std.debug.assert(self.kind == .struct_aref or self.kind == .struct_aset);
        return @intCast(self.code.index);
    }

    /// A frame-special method (see `Kind`). Holds no references and no code of
    /// its own — the kind byte is the entire payload.
    pub fn initFrameSpecial(rt: *Runtime, kind: Kind, arty: i32, original_id: SymbolId) !Value {
        std.debug.assert(kind == .block_given or kind == .block_call or kind == .send or kind == .public_send or kind == .method_call or kind == .bind_call or kind == .binding);
        return Value.fromHeapPtr(try alloc(rt, kind, .{ .none = 0 }, arty, original_id));
    }

    pub fn initIvarAccess(rt: *Runtime, kind: Kind, ivar_id: SymbolId, original_id: SymbolId) !Value {
        std.debug.assert(kind == .ivar_get or kind == .ivar_set);
        const arty: i32 = if (kind == .ivar_get) 0 else 1;
        return Value.fromHeapPtr(try alloc(rt, kind, .{ .ivar = .{ .id = ivar_id } }, arty, original_id));
    }

    pub fn initStructAccess(rt: *Runtime, kind: Kind, index: u32, original_id: SymbolId) !Value {
        std.debug.assert(kind == .struct_aref or kind == .struct_aset);
        const arty: i32 = if (kind == .struct_aref) 0 else 1;
        return Value.fromHeapPtr(try alloc(rt, kind, .{ .index = index }, arty, original_id));
    }

    /// A native method. Holds no references, so nothing to root across the allocation.
    pub fn initNative(rt: *Runtime, fn_addr: usize, arty: i32, original_id: SymbolId) !Value {
        return Value.fromHeapPtr(try alloc(rt, .native, .{ .func = fn_addr }, arty, original_id));
    }

    pub fn initCExt(rt: *Runtime, fn_addr: usize, arty: i32, original_id: SymbolId) !Value {
        return Value.fromHeapPtr(try alloc(rt, .cext, .{ .func = fn_addr }, arty, original_id));
    }

    pub fn initZSuper(rt: *Runtime, original_id: SymbolId) !Value {
        return Value.fromHeapPtr(try alloc(rt, .zsuper, .{ .none = 0 }, 0, original_id));
    }

    pub fn initMissing(rt: *Runtime, original_id: SymbolId) !Value {
        return Value.fromHeapPtr(try alloc(rt, .missing, .{ .none = 0 }, -1, original_id));
    }

    pub fn initISeq(rt: *Runtime, seq_v: Value, cref: Value, original_id: SymbolId) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const seq = scope.holdRef(seq_v);
        const cr = scope.holdRef(cref);

        const d = try alloc(rt, .iseq, .{ .none = 0 }, 0, original_id);
        // Read back *after* the allocation, which is the whole reason the two
        // reference fields are filled here rather than passed in.
        const iseq_val = seq.get();
        d.code = .{ .iseq = iseq_val };
        d.cref = cr.get();
        const iseq_ptr = iseq_val.cast(RISeq);
        const a = iseq_ptr.arity;
        d._arity = if (iseq_ptr.leaf.kind == .none and
            a.post == 0 and !a.has_rest and !a.forwards and
            a.keywords() == 0 and !a.kw_rest and !a.no_block and !a.no_keywords)
            @intCast(a.required + a.optional)
        else
            -1;
        if (iseq_ptr.leaf.kind != .none) {
            d.leaf_min = @intCast(iseq_ptr.arity.minPositional());
            d.leaf_max = if (iseq_ptr.arity.maxPositional()) |m| @intCast(m) else std.math.maxInt(u8);
            switch (iseq_ptr.leaf.kind) {
                .imm => {
                    d.leaf = .{ .kind = .constant };
                    d.leaf_val = iseq_ptr.leaf_val;
                },
                .const0 => {
                    d.leaf = .{ .kind = .constant };
                    d.leaf_val = iseq_ptr.constSlice()[0];
                },
                .sym0 => {
                    d.leaf = .{ .kind = .constant };
                    rt.heap.writeRef(Value.fromHeapPtr(d), &d.leaf_val, rt.id2sym(iseq_ptr.symbolIds()[0]));
                },
                .self_ => d.leaf = .{ .kind = .self_ },
                .param => d.leaf = .{ .kind = .param, .param = iseq_ptr.leaf.param },
                .none => unreachable,
            }
        }
        return Value.fromHeapPtr(d);
    }

    pub fn initISeqBlock(rt: *Runtime, seq_v: Value, cref: Value, epv: Value, blockv: Value, defined_ractor: u32, original_id: SymbolId) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const seq = scope.holdRef(seq_v);
        const cr = scope.holdRef(cref);
        const ep = scope.holdRef(epv);
        const blk = scope.holdRef(blockv);

        const d = try alloc(rt, .bmethod, .{ .none = 0 }, 0, original_id);
        // Read back *after* the allocation, which is the whole reason the two
        // reference fields are filled here rather than passed in.
        d.code = .{ .iseq = seq.get() };
        d.cref = cr.get();
        d.ep = ep.get();
        d.block = blk.get();
        d.defined_ractor = defined_ractor;
        return Value.fromHeapPtr(d);
    }

    /// The cell. `.iseq` passes `none` and fills `code` in once its handles have
    /// survived this call.
    fn alloc(rt: *Runtime, kind: Kind, code: Code, arty: i32, original_id: SymbolId) !*RMethodDef {
        const words = try rt.heap.allocCell(@sizeOf(RMethodDef));
        const d: *RMethodDef = @ptrCast(words.ptr);
        d.* = .{
            .header = .{ .bits = .{ .layout = .method_def } },
            .code = code,
            .cref = Value.qnil,
            .ep = Value.absent,
            .block = Value.qnil,
            .method_type = Value.absent,
            ._arity = arty,
            .original_id = original_id,
            .kind = kind,
        };
        return d;
    }

    pub fn checkRactor(self: *const RMethodDef, rt: *Runtime) Error!void {
        if (self.defined_ractor != any_ractor and self.defined_ractor != rt.ractor_id) {
            return rt.raiseWith(rt.eRuntimeError, "defined with an un-shareable Proc in a different Ractor");
        }
    }

    pub fn arity(self: RMethodDef) Arity {
        return switch (self.kind) {
            .iseq, .bmethod => self.code.iseq.cast(RISeq).arity,
            .cext => if (self._arity < 0) .{
                .required = 0,
                .has_rest = true,
            } else .{
                .required = @intCast(self._arity),
            },
            else => if (self._arity < 0) .{
                .required = @intCast(-self._arity - 1),
                .has_rest = true,
            } else .{
                .required = @intCast(self._arity),
            },
        };
    }
};

/// The body of `method` for a call passing exactly `given` plain positionals.
pub fn overloadFor(method: Value, given: usize) Value {
    const overloads = @atomicLoad(Value, &method.cast(RMethod).body().overloads, .acquire);
    if (!overloads.isHeapObject()) return method;
    for (overloads.cast(RArray).slice()) |m| {
        if (m.cast(RMethod).body().arity().required == given) return m;
    }
    return method;
}

pub const RMethod = struct {
    pub const Visibility = enum {
        public,
        private,
        protected,
    };

    pub const no_name: SymbolId = @fromBackingInt(@intCast(std.math.maxInt(u32)));

    header: ObjectHeader,
    /// The `RFields` holding this object's ivars once it has any: the first word
    /// past the header, where a spilled object keeps it.
    fields: Value = .qnil,
    /// The def's bytecode, `absent` for a native: where `RBlock` keeps its own, so a
    /// frame's code is one load whichever of the two the frame holds. See `codeIseq`.
    iseq: Value,
    def: Value,
    owner: Value,
    /// The chain node a `super` found this entry through, when that is not the first
    /// place its module sits in the receiver's ancestors; `superStartInChain` resumes
    /// after it. nil for an ordinary entry.
    defined_class: Value = .qnil,
    name: SymbolId,
    visibility: Visibility,
    builtin: bool, // whether or not this is a "builtin" method
    lock: Lock = .none,
    /// An alias of a module's method, which `Coverage` counts as that method.
    module_alias: bool = false,
    /// How often this was called, if `Coverage` has counted it. See `Coverage.recordOf`.
    calls: ?*coverage.Method = null,

    pub fn prepareFields(self: *RMethod, rt: *Runtime) Error!void {
        try self.header.prepareSpilledFields(rt);
    }

    comptime {
        std.debug.assert(@offsetOf(RMethod, "iseq") == @offsetOf(RBlock, "iseq"));
        std.debug.assert(@offsetOf(RMethod, "fields") == @sizeOf(ObjectHeader));
        std.debug.assert(@offsetOf(RBlock, "fields") == @sizeOf(ObjectHeader));
    }

    /// Both references are the caller's by-value copies, invisible to the collector,
    /// and `allocCell` below may move what they point at — held, then read back.
    pub fn init(rt: *Runtime, def: Value, owner: Value, name: SymbolId, visibility: Visibility, builtin: bool) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const d = scope.holdRef(def);
        const own = scope.holdRef(owner);

        const words = try rt.heap.allocCell(@sizeOf(RMethod));
        const m: *RMethod = @ptrCast(words.ptr);
        const code = d.get().cast(RMethodDef);
        m.* = .{
            .header = .{ .bits = .{ .layout = .method } },
            .iseq = if (code.kind == .iseq or code.kind == .bmethod) code.code.iseq else Value.absent,
            .def = d.get(),
            .owner = own.get(),
            .name = name,
            .visibility = visibility,
            .builtin = builtin,
        };
        return Value.fromHeapPtr(m);
    }

    /// Duplicates this method entry for `new_owner` (a cloned class/module or
    /// singleton class). The copy drops `builtin` and `@frozen`/`@final` locks
    /// because the copy is a fresh user class/module (stdlib `Delegator` calls
    /// `Kernel.dup` and `undef_method`s copied methods on it).
    pub fn clone(self: *const RMethod, rt: *Runtime, new_owner: Value) error{OutOfMemory}!Value {
        const module_alias = self.module_alias;
        const copy = try init(rt, self.def, new_owner, self.name, self.visibility, false);
        copy.cast(RMethod).module_alias = module_alias;
        try rt.shared.coverage.methodDefined(rt, copy.cast(RMethod));
        return copy;
    }

    pub fn body(self: *const RMethod) *RMethodDef {
        return self.def.cast(RMethodDef);
    }

    /// The class or module that qualifies this method in a backtrace: the body's
    /// original owner, except for `module_function` copies on the module's singleton
    /// class, which keep the singleton class so they read `M.foo`.
    pub fn backtraceOwner(self: *const RMethod) Value {
        const defined_in = self.body().original_owner;
        if (!defined_in.isHeapObject()) return self.owner;
        if (defined_in != self.owner and self.owner.isClass()) {
            if (self.owner.cast(RClass).attached == defined_in) return self.owner;
        }
        return defined_in;
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cMethod = try rt.defineClass("Method", rt.cObject);
        try rt.undefAllocFunc(rt.cMethod);
        for ([_][]const u8{ "call", "()", "[]", "===" }) |name| {
            try rt.defineEntry(rt.cMethod, try rt.intern(name), .{ .frame_special = .{ .kind = .method_call, .arity = -1, .lock = .frozen } }, .public);
        }
        try rt.defineFrozenMethod(rt.cMethod, "arity", getArity);
        try rt.defineFrozenMethod(rt.cMethod, "name", getName);
        try rt.defineFrozenMethod(rt.cMethod, "original_name", getOriginalName);
        try rt.defineFrozenMethod(rt.cMethod, "owner", getOwner);
        try rt.defineFrozenMethod(rt.cMethod, "receiver", getReceiver);
        try rt.defineFrozenMethod(rt.cMethod, "parameters", getParameters);
        try rt.defineFrozenMethod(rt.cMethod, "source_location", getSourceLocation);
        try rt.defineFrozenMethod(rt.cMethod, "source_range", getSourceRange);
        try rt.defineFrozenMethod(rt.cMethod, "==", methodEqual);
        try rt.defineFrozenMethod(rt.cMethod, "eql?", methodEqual);
        try rt.defineFrozenMethod(rt.cMethod, "hash", methodHash);
        try rt.defineFrozenMethod(rt.cMethod, "unbind", methodUnbind);
        try rt.defineFrozenMethod(rt.cMethod, "super_method", superMethod);
        try rt.defineFrozenMethod(rt.mKernel, "method", objMethod);
        try rt.defineFrozenMethod(rt.mKernel, "public_method", objPublicMethod);
        try rt.defineFrozenMethod(rt.mKernel, "singleton_method", objSingletonMethod);

        rt.cUnboundMethod = try rt.defineClass("UnboundMethod", rt.cObject);
        try rt.undefAllocFunc(rt.cUnboundMethod);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "arity", getArity);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "name", getName);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "original_name", getOriginalName);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "owner", getOwner);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "parameters", getParameters);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "source_location", getSourceLocation);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "source_range", getSourceRange);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "bind", unboundBind);
        try rt.defineEntry(rt.cUnboundMethod, try rt.intern("bind_call"), .{ .frame_special = .{ .kind = .bind_call, .arity = -1, .lock = .frozen } }, .public);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "==", methodEqual);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "eql?", methodEqual);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "hash", methodHash);
        try rt.defineFrozenMethod(rt.cUnboundMethod, "super_method", superMethod);
        try rt.defineFrozenMethod(rt.cModule, "instance_method", modInstanceMethod);
        try rt.defineFrozenMethod(rt.cModule, "public_instance_method", modPublicInstanceMethod);
    }

    /// Both are read out of the cell and held: the body can collect, and the bound
    /// receiver may be reachable through this cell and nowhere else.
    fn getArity(_: *Runtime, recv: Value) runtime.Error!Value {
        return Value.fromInt(recv.cast(RMethodObj).entry.cast(RMethod).body().arity().dispatchArity());
    }

    fn getName(rt: *Runtime, recv: Value) runtime.Error!Value {
        return rt.id2sym(recv.cast(RMethodObj).entry.cast(RMethod).name);
    }

    /// The name the body was defined under, whatever it has been aliased to since.
    fn getOriginalName(rt: *Runtime, recv: Value) runtime.Error!Value {
        return rt.id2sym(recv.cast(RMethodObj).entry.cast(RMethod).body().original_id);
    }

    fn getOwner(_: *Runtime, recv: Value) runtime.Error!Value {
        return recv.cast(RMethodObj).owner;
    }

    fn getReceiver(_: *Runtime, recv: Value) runtime.Error!Value {
        return recv.cast(RMethodObj).recv;
    }

    fn getSourceLocation(rt: *Runtime, recv: Value) runtime.Error!Value {
        return iseqSourceLocation(rt, methodIseq(recv) orelse return .qnil);
    }

    fn getSourceRange(rt: *Runtime, recv: Value) runtime.Error!Value {
        return iseqSourceRange(rt, methodIseq(recv) orelse return .qnil);
    }

    fn methodIseq(method: Value) ?*RISeq {
        const def = method.cast(RMethodObj).entry.cast(RMethod).body();
        return if (def.kind == .iseq or def.kind == .bmethod) def.code.iseq.cast(RISeq) else null;
    }

    fn hasSource(rt: *Runtime, iseq: *RISeq) bool {
        return !iseq.trusted and iseq.origin_len != 0 and rt.shared.symbols.nameOf(iseq.origin_path).len != 0;
    }

    /// A `Ruby::SourceRange`, or nil.
    pub fn iseqSourceRange(rt: *Runtime, iseq: *RISeq) runtime.Error!Value {
        if (!hasSource(rt, iseq)) return .qnil;
        // Copied out, as what follows can move it.
        const span = iseq.span;
        const origin_path = iseq.origin_path;
        // `-e` has none either, and there the ISeq just repeats the path.
        const has_absolute = !span.in_eval and std.fs.path.isAbsolute(rt.shared.symbols.nameOf(iseq.absolute_path));
        const absolute_path: ?SymbolId = if (has_absolute) iseq.absolute_path else null;

        const scope = rt.newScope();
        defer scope.release();
        const range = scope.holdRef(try object.RObject.init(rt, rt.cSourceRange));
        inline for (.{ "path", "absolute_path" }, .{ @as(?SymbolId, origin_path), absolute_path }) |name, path_id| {
            const path = scope.holdRef(if (path_id) |id| try rt.newFrozenString(rt.shared.symbols.nameOf(id)) else .qnil);
            const ivar = try rt.intern(name);
            try range.get().writeIvarUnchecked(rt, ivar, path.get());
        }
        inline for (.{ "start_line", "start_column", "end_line", "end_column" }) |name| {
            const ivar = try rt.intern(name);
            try range.get().writeIvarUnchecked(rt, ivar, Value.fromInt(@field(span, name)));
        }
        return range.get();
    }

    pub fn iseqSourceLocation(rt: *Runtime, iseq: *RISeq) runtime.Error!Value {
        if (!hasSource(rt, iseq)) return Value.qnil;
        const line = iseq.span.start_line;

        const scope = rt.newScope();
        defer scope.release();

        const path_str = rt.shared.symbols.nameOf(iseq.origin_path);
        const path_val = scope.holdRef(try rt.newString(path_str));

        const out = scope.hold(RArray, try RArray.init(rt, 2, rt.cArray));
        out.ptr().pushPresized(rt.heap, path_val.get());
        out.ptr().pushPresized(rt.heap, Value.fromInt(line));
        return out.get();
    }

    fn findMissingMethod(rt: *Runtime, obj_in: Value, id: SymbolId, include_all: bool) runtime.Error!?Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(obj_in);
        const id_rtm = try rt.intern("respond_to_missing?");
        if (rt.findMethod(obj.get(), id_rtm) != null) {
            const res = try rt.dispatch(id_rtm, obj.get(), &.{ rt.id2sym(id), Value.fromBool(include_all) });
            if (res.isTruthy()) {
                const def = scope.holdRef(try RMethodDef.initMissing(rt, id));
                const owner = scope.holdRef(rt.realClassOf(obj.get()));
                const entry = scope.holdRef(try RMethod.init(rt, def.get(), owner.get(), id, .public, false));
                return try RMethodObj.init(rt, rt.cMethod, obj.get(), owner.get(), owner.get(), entry.get());
            }
        }
        return null;
    }

    fn objMethod(rt: *Runtime, recv: Value, name: Value) runtime.Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const id = try rt.nameArgToId(name);

        // Delegation is followed at bind time, not at call time: CRuby binds the def as it
        // stands, so redefining what a `.zsuper` entry points at afterwards does not show
        // through. `owner` still comes from the slot the lookup landed in.
        const found = rt.findMethodWithCref(obj.get(), id, rt.currentCref());
        const entry = if (found) |f| rt.resolveZSuper(rt.classOf(obj.get()), f) else null;
        if (entry == null) {
            if (try findMissingMethod(rt, obj.get(), id, true)) |m| return m;
            return rt.raisef(
                rt.eNameError,
                "undefined method '{s}' for class '{s}'",
                .{ rt.shared.symbols.nameOf(id), rt.nameOfClassOf(obj.get()) },
            );
        }

        return RMethodObj.init(
            rt,
            rt.cMethod,
            obj.get(),
            rt.realClassOf(obj.get()),
            found.?.cast(RMethod).owner,
            entry.?,
        );
    }

    fn objPublicMethod(rt: *Runtime, recv: Value, name: Value) runtime.Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const id = try rt.nameArgToId(name);

        const found = rt.findMethodWithCref(obj.get(), id, rt.currentCref());
        const entry = if (found) |f| rt.resolveZSuper(rt.classOf(obj.get()), f) else null;
        if (entry == null or entry.?.cast(RMethod).visibility != .public) {
            if (try findMissingMethod(rt, obj.get(), id, false)) |m| return m;
            return rt.raisef(
                rt.eNameError,
                "undefined method '{s}' for class '{s}'",
                .{ rt.shared.symbols.nameOf(id), rt.nameOfClassOf(obj.get()) },
            );
        }

        return RMethodObj.init(
            rt,
            rt.cMethod,
            obj.get(),
            rt.realClassOf(obj.get()),
            found.?.cast(RMethod).owner,
            entry.?,
        );
    }

    fn objSingletonMethod(rt: *Runtime, recv: Value, name: Value) runtime.Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const obj = scope.holdRef(recv);
        const id = try rt.nameArgToId(name);

        const cur = rt.classOf(obj.get());
        if (cur.isHeapObject() and cur.cast(RClass).attached == obj.get()) {
            var c = cur;
            while (c.isHeapObject() and (c == cur or c.isLayout(.iclass))) : (c = c.cast(RClass).getSuper()) {
                const mt = RClass.chainMethodTable(c);
                if (mt.isHeapObject()) {
                    if (mt.cast(IdTable).get(id)) |mv| {
                        if (mv == Value.qundef) break;
                        const entry = rt.resolveZSuper(cur, mv) orelse break;
                        return RMethodObj.init(
                            rt,
                            rt.cMethod,
                            obj.get(),
                            rt.realClassOf(obj.get()),
                            mv.cast(RMethod).owner,
                            entry,
                        );
                    }
                }
            }
        }
        return rt.raisef(
            rt.eNameError,
            "undefined singleton method '{s}' for '{s}'",
            .{ rt.shared.symbols.nameOf(id), rt.nameOfClassOf(obj.get()) },
        );
    }

    fn methodUnbind(rt: *Runtime, recv: Value) runtime.Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const m = scope.hold(RMethodObj, recv);
        return RMethodObj.init(rt, rt.cUnboundMethod, Value.qnil, rt.classOf(m.ptr().recv), m.ptr().owner, m.ptr().entry);
    }

    /// The method that `super` would call from this one's body, or nil. Like `super`, it
    /// uses the refinements that are active in the body, not in the caller.
    fn superMethod(rt: *Runtime, recv: Value) runtime.Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const m = scope.hold(RMethodObj, recv);
        const bound = rt.isKindOf(recv, rt.cMethod);
        const chain = if (bound) rt.classOf(m.ptr().recv) else m.ptr().klass;
        const entry = m.ptr().entry.cast(RMethod);
        if (entry.body().kind == .missing) return Value.qnil;
        const start = rt.superStartInChain(chain, m.ptr().entry) orelse return Value.qnil;
        const cref = if (entry.iseq == Value.absent) Value.qnil else codeCref(m.ptr().entry);
        const found = rt.findInstanceMethodWithCref(start, entry.body().original_id, cref, entry.def) orelse return Value.qnil;
        const owner = scope.holdRef(found.cast(RMethod).owner);
        const callee = if (found.cast(RMethod).body().kind == .zsuper)
            rt.resolveZSuper(chain, found) orelse return Value.qnil
        else
            try rt.superCallee(chain, start, found);
        return RMethodObj.init(
            rt,
            if (bound) rt.cMethod else rt.cUnboundMethod,
            m.ptr().recv,
            m.ptr().klass,
            owner.get(),
            callee,
        );
    }

    fn methodEqual(_: *Runtime, recv: Value, other: Value) runtime.Error!Value {
        if (recv == other) return Value.qtrue;
        if (!other.isLayout(.bound_method) or other.header().class != recv.header().class) return Value.qfalse;
        const a = recv.cast(RMethodObj);
        const b = other.cast(RMethodObj);
        if (a.recv != b.recv) return Value.qfalse;
        const am = a.entry.cast(RMethod);
        const bm = b.entry.cast(RMethod);
        if (am.def == bm.def) return Value.qtrue;
        // One function defined under two names, as `is_a?` and `kind_of?` are.
        if (am.body().kind == .native and bm.body().kind == .native) {
            return Value.fromBool(am.owner == bm.owner and am.body().func() == bm.body().func());
        }
        if (am.body().kind == .missing and bm.body().kind == .missing) {
            return Value.fromBool(am.body().original_id == bm.body().original_id);
        }
        return Value.qfalse;
    }

    /// The same for any two `methodEqual` calls equal.
    fn methodHash(_: *Runtime, recv: Value) runtime.Error!Value {
        const m = recv.cast(RMethodObj);
        const entry = m.entry.cast(RMethod);
        const body_hash = switch (entry.body().kind) {
            .missing => object.immediateHash(@backingInt(entry.body().original_id)),
            .native => object.immediateHash(entry.body().func()),
            else => referenceHash(entry.def),
        };
        return object.hashToFixnum(object.memHash(std.mem.asBytes(&[_]u64{ referenceHash(m.recv), body_hash })));
    }

    fn unboundBind(rt: *Runtime, recv: Value, obj: Value) runtime.Error!Value {
        try RMethodObj.checkBindable(rt, recv, obj);
        const m = recv.cast(RMethodObj);
        return RMethodObj.init(rt, rt.cMethod, obj, rt.realClassOf(obj), m.owner, m.entry);
    }

    fn modInstanceMethod(rt: *Runtime, recv: Value, name: Value) runtime.Error!Value {
        if (!recv.isClass() and !recv.isModule()) {
            return rt.raisef(rt.eTypeError, "{s} is not a module", .{rt.nameOfClassOf(recv)});
        }
        const id = try rt.nameArgToId(name);
        const found = rt.findInstanceMethodWithCref(recv, id, rt.currentCref(), null);
        const entry = if (found) |f| rt.resolveZSuper(recv, f) else null;
        if (entry == null) {
            var buf: [128]u8 = undefined;
            const mod_name = recv.cast(RClass).class2name(&buf);
            const kind_str = if (recv.isModule()) "module" else "class";
            return rt.raisef(rt.eNameError, "undefined method '{s}' for {s} '{s}'", .{ rt.shared.symbols.nameOf(id), kind_str, mod_name });
        }
        return RMethodObj.init(
            rt,
            rt.cUnboundMethod,
            Value.qnil,
            recv,
            found.?.cast(RMethod).owner,
            entry.?,
        );
    }

    fn modPublicInstanceMethod(rt: *Runtime, recv: Value, name: Value) runtime.Error!Value {
        if (!recv.isClass() and !recv.isModule()) {
            return rt.raisef(rt.eTypeError, "{s} is not a module", .{rt.nameOfClassOf(recv)});
        }
        const id = try rt.nameArgToId(name);
        const found = rt.findInstanceMethodWithCref(recv, id, rt.currentCref(), null);
        const entry = if (found) |f| rt.resolveZSuper(recv, f) else null;
        if (entry == null or entry.?.cast(RMethod).visibility != .public) {
            var buf: [128]u8 = undefined;
            const mod_name = recv.cast(RClass).class2name(&buf);
            const kind_str = if (recv.isModule()) "module" else "class";
            return rt.raisef(rt.eNameError, "undefined method '{s}' for {s} '{s}'", .{ rt.shared.symbols.nameOf(id), kind_str, mod_name });
        }
        return RMethodObj.init(
            rt,
            rt.cUnboundMethod,
            Value.qnil,
            recv,
            found.?.cast(RMethod).owner,
            entry.?,
        );
    }

    /// `tag` and `name` are Symbols (static or heap `RSymbol`) or nil.
    fn pushParam(rt: *Runtime, out_v: Value, tag_v: Value, name_v: ?Value) !void {
        const scope = rt.newScope();
        defer scope.release();
        const out = scope.holdRef(out_v);
        const tag = scope.holdRef(tag_v);
        const name = if (name_v) |n| scope.holdRef(n) else null;
        const p = scope.holdRef(try RArray.init(rt, if (name != null) 2 else 1, rt.cArray));
        p.get().cast(RArray).pushPresized(rt.heap, tag.get());
        if (name) |n| p.get().cast(RArray).pushPresized(rt.heap, n.get());
        try out.get().cast(RArray).push(rt, p.get());
    }

    /// Appends an ISeq's parameter list to `out`. Outside a lambda a positional
    /// that isn't optional is still reported `:opt`: a proc doesn't insist on it.
    pub fn pushIseqParams(rt: *Runtime, out_v: Value, iseq_v: Value, strict: bool) !void {
        const scope = rt.newScope();
        defer scope.release();
        const out = scope.holdRef(out_v);
        const seq = scope.holdRef(iseq_v);

        const id_req = try rt.intern(if (strict) "req" else "opt");
        const id_opt = try rt.intern("opt");
        const id_rest = try rt.intern("rest");
        const id_keyreq = try rt.intern("keyreq");
        const id_key = try rt.intern("key");
        const id_keyrest = try rt.intern("keyrest");
        const id_nokey = try rt.intern("nokey");
        const id_block = try rt.intern("block");

        const arity = seq.get().cast(RISeq).arity;
        var local_idx: usize = 0;
        const positional = [_]struct { count: usize, tag: SymbolId }{
            .{ .count = arity.required, .tag = id_req },
            .{ .count = arity.optional, .tag = id_opt },
            .{ .count = @intFromBool(arity.has_rest and !arity.forwards), .tag = id_rest },
            .{ .count = arity.post, .tag = id_req },
        };
        for (positional) |group| {
            for (0..group.count) |_| {
                const name = localName(rt, seq.get(), local_idx);
                local_idx += 1;
                try pushParam(rt, out.get(), rt.id2sym(group.tag), name);
            }
        }

        if (arity.forwards) {
            const id_star = try rt.intern("*");
            const id_dstar = try rt.intern("**");
            const id_amp = try rt.intern("&");
            try pushParam(rt, out.get(), rt.id2sym(id_rest), rt.id2sym(id_star));
            try pushParam(rt, out.get(), rt.id2sym(id_keyrest), rt.id2sym(id_dstar));
            try pushParam(rt, out.get(), rt.id2sym(id_block), rt.id2sym(id_amp));
            return;
        }

        // The locals keep declaration order; the keyword table is sorted by name.
        const kw_count = seq.get().cast(RISeq).kwNameSlice().len;
        for (0..kw_count) |_| {
            const name = localName(rt, seq.get(), local_idx) orelse Value.qnil;
            local_idx += 1;
            const j = std.mem.indexOfScalar(Value, seq.get().cast(RISeq).kwNameSlice(), name) orelse continue;
            try pushParam(rt, out.get(), rt.id2sym(if (arity.kwRequiredAt(j)) id_keyreq else id_key), name);
        }

        if (arity.kw_rest) {
            try pushParam(rt, out.get(), rt.id2sym(id_keyrest), localName(rt, seq.get(), local_idx));
            local_idx += 1;
        } else if (arity.no_keywords) {
            try pushParam(rt, out.get(), rt.id2sym(id_nokey), null);
        }
        if (arity.no_block) {
            const id_noblock = try rt.intern("noblock");
            try pushParam(rt, out.get(), rt.id2sym(id_noblock), null);
        }
        if (arity.has_block) try pushParam(rt, out.get(), rt.id2sym(id_block), localName(rt, seq.get(), local_idx));
    }

    /// The parameter's name, or null for one the compiler named itself.
    fn localName(rt: *Runtime, iseq: Value, index: usize) ?Value {
        const ids = iseq.cast(RISeq).localIds();
        if (index >= ids.len) return null;
        if (std.mem.startsWith(u8, rt.id2name(ids[index]), "%")) return null;
        return rt.id2sym(ids[index]);
    }

    fn getParameters(rt: *Runtime, recv: Value) runtime.Error!Value {
        return parameters(rt, recv.cast(RMethodObj).entry);
    }

    /// Those of the method `entry`.
    pub fn parameters(rt: *Runtime, entry: Value) runtime.Error!Value {
        const scope = rt.newScope();
        defer scope.release();

        const held = scope.holdRef(entry);
        const out = scope.holdRef(try RArray.init(rt, 0, rt.cArray));

        const id_req = try rt.intern("req");
        const id_rest = try rt.intern("rest");

        // Read after the allocations above: they move the entry.
        const def = held.get().cast(RMethod).body();

        if (def.kind == .iseq or def.kind == .bmethod) {
            try pushIseqParams(rt, out.get(), def.code.iseq, true);
            return out.get();
        }

        const ar = def.arity().dispatchArity();
        if (ar >= 0) {
            var i: usize = 0;
            while (i < @as(usize, @intCast(ar))) : (i += 1) {
                try pushParam(rt, out.get(), rt.id2sym(id_req), null);
            }
        } else {
            const req_count: usize = @intCast(-ar - 1);
            var i: usize = 0;
            while (i < req_count) : (i += 1) {
                try pushParam(rt, out.get(), rt.id2sym(id_req), null);
            }
            try pushParam(rt, out.get(), rt.id2sym(id_rest), null);
        }

        return out.get();
    }
};

/// A method detached from the lookup that found it: `obj.method(:foo)`. `owner` is the
/// entry's owner read at bind time, which is what `Method#owner` reports; `klass` is the
/// receiver's real class, so a singleton bind inspects as `Class#new` where CRuby says
/// `#<Class:A>(Class)#new`. For an `UnboundMethod`, `klass` is the class or module the
/// method was looked up in, which is where `super_method` starts from.
pub const RMethodObj = struct {
    header: ObjectHeader,
    recv: Value,
    klass: Value,
    owner: Value,
    entry: Value,

    pub fn checkBindable(rt: *Runtime, unbound: Value, obj: Value) runtime.Error!void {
        const m = unbound.cast(RMethodObj);
        if (m.owner.isClass() and !rt.isKindOf(obj, m.owner)) {
            var buf: [128]u8 = undefined;
            return rt.raisef(rt.eTypeError, "bind argument must be an instance of {s}", .{m.owner.cast(RClass).class2name(&buf)});
        }
    }

    pub fn init(rt: *Runtime, class: Value, recv: Value, klass: Value, owner: Value, entry: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const rc = scope.holdRef(recv);
        const kl = scope.holdRef(klass);
        const ow = scope.holdRef(owner);
        const en = scope.holdRef(entry);

        const words = try rt.heap.allocCell(@sizeOf(RMethodObj));
        const m: *RMethodObj = @ptrCast(words.ptr);
        m.* = .{
            .header = .{ .bits = .{ .layout = .bound_method }, .class = cls.get() },
            .recv = rc.get(),
            .klass = kl.get(),
            .owner = ow.get(),
            .entry = en.get(),
        };
        return Value.fromHeapPtr(m);
    }
};

/// `Primitive.rb_method_dup(m)`: a new Method or UnboundMethod over the same
/// receiver and entry, with no ivars or singleton class yet.
pub fn primitiveMethodDup(rt: *Runtime, m_in: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const m = scope.holdRef(m_in);
    const src = m.get().cast(RMethodObj);
    // The real class: a singleton class of `m` stays with `m`.
    return RMethodObj.init(rt, rt.realClassOf(m.get()), src.recv, src.klass, src.owner, src.entry);
}

/// A lexical scope, in the sense constant lookup means it: the chain of `class` and
/// `module` bodies a piece of code is written *inside*. CRuby's `rb_cref_t`, with the
/// same three fields.
pub const RCRef = struct {
    header: ObjectHeader,
    /// The class or module whose body this is, or the receiver object itself when
    /// `lazy_singleton` is set (for `instance_eval` / `instance_exec`, where the
    /// singleton class is materialized only on definition).
    class_or_self: Value,
    next: Value,
    refinements: Value = Value.qnil,
    visibility: RMethod.Visibility,
    is_module_func: bool = false,
    no_singleton: bool = false,
    pushed_by_eval: bool = false,
    is_instance_eval: bool = false,
    lazy_singleton: bool = false,
    has_refinements: bool = false,
    is_refined_proc: bool = false,

    pub fn init(rt: *Runtime, class_or_self: Value, next: Value, visibility: RMethod.Visibility) !Value {
        // Both arguments are the caller's by-value copies, invisible to the collector,
        // and `allocCell` below may move what they point at. Held, then read back.
        const scope = rt.newScope();
        defer scope.release();
        const cos = scope.holdRef(class_or_self);
        const nxt = scope.holdRef(next);

        const words = try rt.heap.allocCell(@sizeOf(RCRef));
        const cref: *RCRef = @ptrCast(words.ptr);
        const nxt_val = nxt.get();
        cref.* = .{
            .header = .{ .bits = .{ .layout = .cref }, .class = rt.cCRef },
            .class_or_self = cos.get(),
            .next = nxt_val,
            .visibility = visibility,
            .is_module_func = false,
            .has_refinements = nxt_val.isCref() and nxt_val.cast(RCRef).has_refinements,
        };
        return Value.fromHeapPtr(cref);
    }

    pub fn duplicate(rt: *Runtime, src_v: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const src = scope.hold(RCRef, src_v);
        const refs = scope.holdRef(if (src.ptr().refinements.isHeapObject())
            try IdentityHash.copy(rt, src.ptr().refinements, Value.absent)
        else
            Value.qnil);

        const words = try rt.heap.allocCell(@sizeOf(RCRef));
        const copy: *RCRef = @ptrCast(words.ptr);
        const s = src.ptr();
        copy.* = .{
            .header = .{ .bits = .{ .layout = .cref }, .class = rt.cCRef },
            .class_or_self = s.class_or_self,
            .next = s.next,
            .refinements = refs.get(),
            .visibility = s.visibility,
            .is_module_func = s.is_module_func,
            .no_singleton = s.no_singleton,
            .pushed_by_eval = s.pushed_by_eval,
            .is_instance_eval = s.is_instance_eval,
            .lazy_singleton = s.lazy_singleton,
            .has_refinements = s.has_refinements,
            .is_refined_proc = s.is_refined_proc,
        };
        return Value.fromHeapPtr(copy);
    }

    /// Shallow copy for a method body: resets visibility to public and clears
    /// `is_module_func`, keeping `refinements` shared so later `refine` blocks
    /// in the same module remain visible.
    pub fn forMethod(rt: *Runtime, src_v: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const src = scope.hold(RCRef, src_v);

        const words = try rt.heap.allocCell(@sizeOf(RCRef));
        const copy: *RCRef = @ptrCast(words.ptr);
        const s = src.ptr();
        copy.* = .{
            .header = .{ .bits = .{ .layout = .cref }, .class = rt.cCRef },
            .class_or_self = s.class_or_self,
            .next = s.next,
            .refinements = s.refinements,
            .visibility = .public,
            .is_module_func = false,
            .no_singleton = s.no_singleton,
            .pushed_by_eval = s.pushed_by_eval,
            .is_instance_eval = s.is_instance_eval,
            .lazy_singleton = s.lazy_singleton,
            .has_refinements = s.has_refinements,
            .is_refined_proc = s.is_refined_proc,
        };
        return Value.fromHeapPtr(copy);
    }

    pub fn outer(self: *const RCRef) ?*RCRef {
        if (!self.next.isHeapObject()) return null;
        return self.next.cast(RCRef);
    }

    pub fn crefClass(self: *const RCRef) Value {
        const k = self.class_or_self;
        if (self.lazy_singleton) {
            std.debug.assert(k.isHeapObject());
            return k.classOf();
        }
        std.debug.assert(k.isClass() or k.isModule());
        return k;
    }

    /// The innermost scope constants are read from and assigned in.
    pub fn lexical(self: *RCRef) *RCRef {
        var s = self;
        while (s.pushed_by_eval) s = s.outer() orelse break;
        return s;
    }

    /// The class/module where `@@cvar` reads and writes land: skips both block
    /// `instance_exec`/`module_exec` (`pushed_by_eval`) and string `instance_eval`
    /// (`is_instance_eval`), which use the caller's class variable scope.
    pub fn cvarClass(self: *RCRef) Value {
        var s = self;
        while (s.pushed_by_eval or s.is_instance_eval) s = s.outer() orelse break;
        return s.crefClass();
    }

    /// Whether this scope is directly open on `target` (for `define_method`
    /// visibility / `module_function` propagation). Under `lazy_singleton`, the
    /// scope is open on `class_or_self`'s singleton class, not its class.
    pub fn isOpenOn(self: *const RCRef, target: Value) bool {
        if (self.no_singleton) return false;
        if (self.lazy_singleton) return target.isClass() and target.cast(RClass).attached == self.class_or_self;
        return self.class_or_self == target;
    }

    /// Where a `def`, `alias`, or constant/class definition under this scope lands.
    pub fn definitionTarget(self: *RCRef, rt: *Runtime) Error!Value {
        if (self.no_singleton) return rt.raiseWith(rt.eTypeError, "can't define singleton");
        if (self.lazy_singleton) return rt.singletonClassOf(self.class_or_self);
        return self.class_or_self;
    }

    /// The scope `instance_eval` and `instance_exec` run code in: `obj`'s singleton
    /// class for classes and `nil`/`true`/`false`, `obj` itself (with `lazy_singleton`
    /// so its singleton class is materialized only on definition) for plain heap
    /// objects and modules, or `obj`'s class with `no_singleton` for values that
    /// cannot have a singleton class.
    pub fn forInstance(rt: *Runtime, obj: Value, enclosing: Value) Error!Value {
        const scope = rt.newScope();
        defer scope.release();
        const o = scope.holdRef(obj);
        const out = scope.holdRef(enclosing);
        const special = Runtime.cannotHaveSingleton(o.get());
        const lazy = !special and o.get().isHeapObject() and !o.get().isClass();
        const target = if (special)
            rt.classOf(o.get())
        else if (lazy)
            o.get()
        else
            try rt.singletonClassOf(o.get());
        const cref = try RCRef.init(rt, target, out.get(), .public);
        cref.cast(RCRef).no_singleton = special;
        cref.cast(RCRef).is_instance_eval = true;
        cref.cast(RCRef).lazy_singleton = lazy;
        return cref;
    }

    fn crefVisibility(rt: *Runtime, self: Value) Error!Value {
        return rt.id2sym(try rt.intern(@tagName(self.cast(RCRef).visibility)));
    }

    /// The *lexically* enclosing scope — `class A; class B` walks B to A — not the
    /// caller's. Nothing on a cref reaches the call stack; `rb_caller_cref` is how
    /// you cross frames.
    fn crefOuter(_: *Runtime, self: Value) Error!Value {
        return self.cast(RCRef).next;
    }

    fn crefKlass(_: *Runtime, self: Value) Error!Value {
        return self.cast(RCRef).crefClass();
    }

    pub fn initialize(rt: *Runtime) !void {
        try rt.undefAllocFunc(rt.cCRef);
        try rt.defineFrozenMethod(rt.cCRef, "visibility", crefVisibility);
        try rt.defineFrozenMethod(rt.cCRef, "outer", crefOuter);
        try rt.defineFrozenMethod(rt.cCRef, "klass", crefKlass);
    }
};

pub fn primitiveSetEndProc(rt: *Runtime, blk: Value, once: Value) Error!Value {
    if (!blk.isLayout(.block)) {
        return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Proc)", .{rt.nameOfClassOf(blk)});
    }
    // An `END` block registers once, however many times its site runs.
    if (once.isTruthy() and blk.cast(RBlock).iseq.cast(RISeq).end_registered) return blk;
    const registered = try rt.setEndProc(blk);
    // Read from the returned block: registering can move the ISeq.
    if (once.isTruthy()) registered.cast(RBlock).iseq.cast(RISeq).end_registered = true;
    return registered;
}

/// `Primitive.rb_block_lambda(strict)`: the method's block as a lambda. A Proc
/// passed with `&` raises when `strict`, and is returned as it is otherwise.
pub fn primitiveBlockLambda(rt: *Runtime, strict: Value) Error!Value {
    const blk = rt.vm.methodBlock();
    if (!blk.isLayout(.block)) return rt.raiseWith(rt.eArgumentError, "tried to create Proc object without a block");
    if (blk.cast(RBlock).isLambda()) return blk;
    if (blk.cast(RBlock).isProc()) {
        if (!strict.isTruthy()) return blk;
        return rt.raiseWith(rt.eArgumentError, "the lambda method requires a literal block");
    }
    const reified = try rt.vm.reifyBlock(blk);
    reified.cast(RBlock).markLambda();
    return reified;
}

fn execUnder(rt: *Runtime, obj: Value, blk: Value, module_exec: bool) Error!Value {
    if (!blk.isLayout(.block)) return rt.raiseWith(rt.eLocalJumpError, "no block given");
    const scope = rt.newScope();
    defer scope.release();
    const o = scope.holdRef(obj);
    const b = scope.holdRef(blk);

    const cref = scope.holdRef(if (module_exec)
        try RCRef.init(rt, o.get(), b.get().cast(RBlock).cref, .public)
    else
        try RCRef.forInstance(rt, o.get(), b.get().cast(RBlock).cref));
    const src = b.get().cast(RBlock);
    cref.get().cast(RCRef).pushed_by_eval = true;
    const run = try RBlock.init(rt, rt.cProc, src.iseq, cref.get(), o.get(), src.block, src.ep);
    run.cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(run, &run.cast(RBlock).home, b.get().cast(RBlock).home);
    return run;
}

/// `Primitive.rb_instance_exec(obj, blk)`: `blk` rebound with `obj` as self, its
/// `def`s landing on `obj`'s singleton class.
pub fn primitiveInstanceExec(rt: *Runtime, obj: Value, blk: Value) Error!Value {
    return execUnder(rt, obj, blk, false);
}

/// `Primitive.rb_proc_new(klass, blk)`: `blk` as an instance of `klass`, which is
/// `blk` itself when it already is one.
/// `Primitive.rb_proc_parameters(proc, strict)`: `strict` reports them as a lambda would.
pub fn primitiveProcParameters(rt: *Runtime, blk: Value, strict: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(blk);
    const out = scope.holdRef(try RArray.init(rt, 0, rt.cArray));
    try RMethod.pushIseqParams(rt, out.get(), b.get().cast(RBlock).iseq, strict.isTruthy());
    return out.get();
}

pub fn primitiveProcSourceLocation(rt: *Runtime, blk: Value) Error!Value {
    return RMethod.iseqSourceLocation(rt, blk.cast(RBlock).iseq.cast(RISeq));
}

pub fn primitiveProcSourceRange(rt: *Runtime, blk: Value) Error!Value {
    return RMethod.iseqSourceRange(rt, blk.cast(RBlock).iseq.cast(RISeq));
}

pub fn primitiveProcNew(rt: *Runtime, klass: Value, blk: Value) Error!Value {
    if (!blk.isLayout(.block)) return rt.raiseWith(rt.eArgumentError, "tried to create Proc object without a block");
    if (blk.header().class == klass) return blk;
    const scope = rt.newScope();
    defer scope.release();
    const b = scope.holdRef(blk);
    const src = b.get().cast(RBlock);
    const copy = try RBlock.init(rt, klass, src.iseq, src.cref, src.self, src.block, src.ep);
    copy.cast(RBlock).header.bits.payload = b.get().cast(RBlock).header.bits.payload;
    rt.heap.writeRef(copy, &copy.cast(RBlock).home, b.get().cast(RBlock).home);
    return copy;
}

/// `Primitive.rb_module_exec(mod, blk)`: `blk` rebound to run as if in `mod`'s body.
pub fn primitiveModuleExec(rt: *Runtime, mod: Value, blk: Value) Error!Value {
    return execUnder(rt, mod, blk, true);
}

/// `Primitive.rb_cvar_base(cref, strict)`: the class a bare `@@x` belongs to, looking
/// out past singleton classes and eval'd blocks. Reaching the top level raises when
/// `strict`.
pub fn primitiveCvarBase(rt: *Runtime, cref: Value, strict: Value) Error!Value {
    var c = cref.cast(RCRef);
    while (c.outer()) |out| {
        const k = c.crefClass();
        const singleton = k.isClass() and k.cast(RClass).attached != Value.absent;
        if (!singleton and !c.pushed_by_eval and !c.is_instance_eval) return k;
        c = out;
    }
    if (strict.isTruthy()) return rt.raiseWith(rt.eRuntimeError, "class variable access from toplevel");
    return c.crefClass();
}

pub fn primitiveCallerCref(rt: *Runtime) Error!Value {
    return rt.vm.callerScopeCref() orelse rt.top_cref;
}

/// Hashes which object `v` is, not what it contains.
fn referenceHash(v: Value) u64 {
    return if (v.isHeapObject()) object.identityHash(v) else object.immediateHash(v.raw());
}

pub const RBlock = struct {
    header: ObjectHeader,
    fields: Value = .qnil,
    iseq: Value,
    cref: Value,
    self: Value,
    block: Value,
    ep: Value,
    /// The method entry of the frame the block was made in, which a `super` inside
    /// it resumes above. nil outside any method.
    home: Value = .qnil,

    pub fn prepareFields(self: *RBlock, rt: *Runtime) Error!void {
        try self.header.prepareSpilledFields(rt);
    }

    /// All references are the caller's by-value copies, invisible to the
    /// collector — held, then read back, the same shape as `RMethod.initISeq`.
    /// `ep` is usually an immediate (a fixnum stack offset or qnil), but for a
    /// block over an escaped frame it is the env `ArrayBuffer` — a heap reference,
    /// so it is held like the rest (`holdRef` passes immediates through untouched).
    /// `class` is `Proc` so a block that escapes as a value dispatches `#call`;
    /// blocks that only serve `yield` never read it.
    pub fn init(rt: *Runtime, class: Value, iseq: Value, cref: Value, self_v: Value, block: Value, ep: Value) !Value {
        const scope = rt.newScope();
        defer scope.release();
        const cls = scope.holdRef(class);
        const seq = scope.holdRef(iseq);
        const cr = scope.holdRef(cref);
        const slf = scope.holdRef(self_v);
        const blk = scope.holdRef(block);
        const en = scope.holdRef(ep);

        const words = try rt.heap.allocCell(@sizeOf(RBlock));
        const b: *RBlock = @ptrCast(words.ptr);
        b.* = .{
            // Born a lambda only from `->`; `Kernel#lambda` makes one of a literal block.
            .header = .{ .bits = .{ .layout = .block, .payload = .{ .block = .{ .lambda = @intFromBool(seq.get().cast(RISeq).arity.lambda) } } }, .class = cls.get() },
            .iseq = seq.get(),
            .cref = cr.get(),
            .self = slf.get(),
            .block = blk.get(),
            .ep = en.get(),
        };
        return Value.fromHeapPtr(b);
    }

    pub fn arity(self: *RBlock) Arity {
        return self.iseq.cast(RISeq).arity;
    }

    pub fn isLambda(self: *const RBlock) bool {
        return self.header.bits.payload.block.lambda == 1;
    }

    pub fn isProc(self: *const RBlock) bool {
        return self.header.bits.payload.block.proc == 1;
    }

    pub fn markLambda(self: *RBlock) void {
        self.header.bits.payload.block.lambda = 1;
    }

    pub fn markProc(self: *RBlock) void {
        self.header.bits.payload.block.proc = 1;
    }

    pub fn isIsolated(self: *const RBlock) bool {
        return self.header.bits.payload.block.isolated == 1;
    }

    pub fn markIsolated(self: *RBlock) void {
        self.header.bits.payload.block.isolated = 1;
    }

    pub fn isSymbolProc(self: *const RBlock) bool {
        return self.header.bits.payload.block.symbol_proc == 1;
    }

    pub fn markSymbolProc(self: *RBlock) void {
        self.header.bits.payload.block.symbol_proc = 1;
    }

    fn procLambdaP(_: *Runtime, self: Value) Value {
        return Value.fromBool(self.cast(RBlock).isLambda());
    }

    fn isRefinedProc(blk: *const RBlock) bool {
        return blk.cref.isCref() and blk.cref.cast(RCRef).is_refined_proc;
    }

    fn procEqual(rt: *Runtime, self: Value, other: Value) Value {
        if (!other.isLayout(.block)) return Value.qfalse;
        if (rt.realClassOf(self) != rt.realClassOf(other)) return Value.qfalse;
        const a = self.cast(RBlock);
        const b = other.cast(RBlock);
        if (a.cref != b.cref and (isRefinedProc(a) or isRefinedProc(b))) return Value.qfalse;
        return Value.fromBool(
            a.iseq == b.iseq and
                a.self == b.self and
                a.ep == b.ep and
                a.block == b.block and
                a.isLambda() == b.isLambda(),
        );
    }

    /// The same for any two `procEqual` calls equal. `ep` can be hashed because a
    /// block that became a value has its env on the heap, where it stays.
    fn procHash(_: *Runtime, self: Value) Error!Value {
        const b = self.cast(RBlock);
        const words = [_]u64{ referenceHash(b.iseq), referenceHash(b.self), referenceHash(b.ep) };
        return object.hashToFixnum(object.memHash(std.mem.asBytes(&words)));
    }

    pub fn procArity(_: *Runtime, self: Value) Error!Value {
        const blk = self.cast(RBlock);
        const ar = blk.arity();
        const n = ar.dispatchArity();
        // Only a rest makes a proc's count a range; optionals just go unfilled.
        if (blk.isLambda() or ar.has_rest or n >= 0) return Value.fromInt(n);
        return Value.fromInt(-n - 1);
    }

    pub fn initialize(rt: *Runtime) !void {
        rt.cProc = try rt.defineClass("Proc", rt.cObject);
        try rt.defineFrozenMethod(rt.cProc, "lambda?", procLambdaP);
        try rt.defineFrozenMethod(rt.cProc, "==", procEqual);
        try rt.defineFrozenMethod(rt.cProc, "eql?", procEqual);
        try rt.defineFrozenMethod(rt.cProc, "hash", procHash);
        try rt.undefAllocFunc(rt.cProc);
        // Frame-special, public, variadic (the receiver block's own arity governs;
        // see the `.block_call` arm of the `.call` opcode). Public because a call
        // always names an explicit receiver (`f.call`), never `self`.
        //
        // `===` is one of them because `Proc#===` *is* a call: it exists so a proc
        // can be a `when` condition, and `case/when` calls `===` on the condition.
        for ([_][]const u8{ "call", "()", "[]", "yield", "===" }) |name| {
            const id = try rt.intern(name);
            try rt.defineEntry(rt.cProc, id, .{ .frame_special = .{ .kind = .block_call, .arity = -1, .lock = .frozen } }, .public);
        }
    }
};

/// `bodyv` is the block, or the `Proc`/`Method` passed as `define_method`'s second
/// argument. `crefv` is the scope whose visibility applies, `nil` for public on
/// `targetv`, or `true` to define publicly on `targetv`'s singleton class
/// (`define_singleton_method`).
pub fn primitiveDefineMethod(rt: *Runtime, targetv: Value, namev: Value, bodyv: Value, crefv: Value) !Value {

    // singletonClassOf and nameArgToId can allocate, so hold all arguments.
    const scope = rt.newScope();
    defer scope.release();

    const body = scope.holdRef(bodyv);
    const name = scope.holdRef(namev);
    const cref = scope.holdRef(crefv);
    const target = scope.holdRef(if (cref.get() == Value.qtrue)
        try rt.singletonClassOf(targetv)
    else
        targetv);

    if (target.get().isFrozen()) return rt.raiseFrozen(target.get());

    const id = try rt.nameArgToId(name.get());
    // The caller's `private`/`module_function` only reach a method defined on the
    // class that scope is open on.
    // The top-level scope is open on Object, but its self is main.
    const in_scope = cref.get().isCref() and cref.get() != rt.top_cref and cref.get().cast(RCRef).isOpenOn(target.get());
    const visibility = if (in_scope) cref.get().cast(RCRef).visibility else .public;
    const is_module_func = in_scope and cref.get().cast(RCRef).is_module_func;

    if (body.get().isLayout(.block)) {
        const owner: u32 = if (@import("ractor.zig").isShareable(rt, body.get())) RMethodDef.any_ractor else rt.ractor_id;
        const blk = body.get().cast(RBlock);
        if (blk.cref.isCref() and blk.cref.cast(RCRef).is_refined_proc) {
            return rt.raiseWith(rt.eArgumentError, "can't define method with a refined Proc");
        }
        try rt.defineEntry(target.get(), id, .{ .block = .{
            .iseq = blk.iseq,
            .cref = blk.cref,
            .ep = blk.ep,
            .block = blk.block,
            .ractor = owner,
        } }, visibility);
        if (is_module_func) {
            const sclass = scope.holdRef(try rt.singletonClassOf(target.get()));
            const b = body.get().cast(RBlock);
            try rt.defineEntry(sclass.get(), id, .{ .block = .{
                .iseq = b.iseq,
                .cref = b.cref,
                .ep = b.ep,
                .block = b.block,
                .ractor = owner,
            } }, .public);
        }
        return rt.id2sym(id);
    }
    if (body.get().isLayout(.bound_method)) {
        const mobj = body.get();
        const owner = mobj.cast(RMethodObj).owner;
        if (owner.isClass() and !Runtime.chainHas(target.get(), owner)) {
            var buf: [128]u8 = undefined;
            return rt.raisef(
                rt.eTypeError,
                "bind argument must be a subclass of {s}",
                .{owner.cast(RClass).class2name(&buf)},
            );
        }

        try rt.defineEntry(target.get(), id, .{ .existing = .{ .def = mobj.cast(RMethodObj).entry.cast(RMethod).def } }, visibility);
        if (is_module_func) {
            const sclass = scope.holdRef(try rt.singletonClassOf(target.get()));
            const m = body.get();
            try rt.defineEntry(sclass.get(), id, .{ .existing = .{ .def = m.cast(RMethodObj).entry.cast(RMethod).def } }, .public);
        }
        return rt.id2sym(id);
    }
    return rt.raisef(
        rt.eTypeError,
        "wrong argument type {s} (expected Proc/Method/UnboundMethod)",
        .{rt.nameOfClassOf(body.get())},
    );
}

/// A frame's method slot holds whichever code object is running — an `RMethod`
/// for a method (or class body), an `RBlock` for a block. These two accessors
/// are what the interpreter's frame-relative reads (`Views.reload`,
/// `load_cref`) go through so neither caller carries the layout switch.
/// `codeIseq` needs none: both keep their code at the same offset, so it is one
/// load on every call and return.
pub fn codeIseq(v: Value) Value {
    std.debug.assert(v.header().bits.layout == .method or v.header().bits.layout == .block);
    return v.cast(RBlock).iseq;
}

/// Whether `v`'s locals nest inside the scope that created it: a block's, and a
/// `define_method` body's, whose frame is a method frame.
pub fn nestsInOuter(v: Value) bool {
    return v.isLayout(.block) or (v.isLayout(.method) and v.cast(RMethod).body().kind == .bmethod);
}

/// The env a code object captured when it was created: an `RBlock`'s `ep`, or the
/// same ep carried on the def of a `define_method` body, whose frame is a method
/// frame but whose locals still nest inside the block's creator.
pub fn codeEp(v: Value) Value {
    return switch (v.header().bits.layout) {
        .method => v.cast(RMethod).body().ep,
        .block => v.cast(RBlock).ep,
        else => unreachable,
    };
}

pub fn codeCref(v: Value) Value {
    return switch (v.header().bits.layout) {
        .method => v.cast(RMethod).body().cref,
        .block => v.cast(RBlock).cref,
        else => unreachable,
    };
}

pub fn codeBacktraceOwner(v: Value) Value {
    if (v.isLayout(.method)) return v.cast(RMethod).backtraceOwner();
    if (v.isLayout(.block)) {
        const home = v.cast(RBlock).home;
        if (home.isLayout(.method)) return home.cast(RMethod).backtraceOwner();
    }
    return Value.qnil;
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const RString = @import("string.zig").RString;

test "lambda-ness belongs to the block at run time, as CRuby's is_lambda does" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // A proc called with `call` binds loosely and a lambda strictly; `return` stops at
    // the nearest frame run as a lambda, however the block was written, and a proc
    // whose method is gone has nowhere to return to.
    const v = try vm.evalString(mem,
        \\class OwnLambda
        \\  def lambda(&blk) = blk
        \\
        \\  def run
        \\    pr = lambda { return 1 }
        \\    pr.call
        \\    2
        \\  end
        \\end
        \\def make_proc = proc { return 5 }
        \\def t
        \\  yield
        \\rescue => e
        \\  [e.class, e.message]
        \\end
        \\pr = proc { |a, b| [a, b] }
        \\pv = proc { |a, *r| [a, r] }
        \\la = lambda { |a, b| [a, b] }
        \\def yield_to
        \\  yield [1, 2]
        \\end
        \\def ret_via_call
        \\  pr = proc { |x| return x * 10 }
        \\  pr.call(4)
        \\  :not_here
        \\end
        \\def lambda_from_yield
        \\  l = lambda { |x| return x + 1 }
        \\  [1, 2].map(&l)
        \\end
        \\def nested_in_lambda
        \\  l = lambda { [5].each { |i| return i }; :no }
        \\  [l.call, :after]
        \\end
        \\r = [pr.call(1), pr.call(1, 2, 3), pr.call([4, 5]), pr.(9), pv.call(1), pv.call(1, 2, 3), pv.call([1, 2, 3]),
        \\ la.call(1, 2), t { la.call(1) }, t { la.call([1, 2]) }, yield_to(&pr), t { yield_to(&la) }, ret_via_call, lambda_from_yield,
        \\ nested_in_lambda, OwnLambda.new.run, t { make_proc.call }, pr.lambda?, la.lambda?, proc(&la).lambda?, t { lambda(&pr) }, lambda(&la).equal?(la)]
        \\r.inspect
    );
    try testing.expectEqualStrings(
        \\[[1, nil], [1, 2], [4, 5], [9, nil], [1, []], [1, [2, 3]], [1, [2, 3]], [1, 2], [ArgumentError, "wrong number of arguments (given 1, expected 2)"], [ArgumentError, "wrong number of arguments (given 1, expected 2)"], [1, 2], [ArgumentError, "wrong number of arguments (given 1, expected 2)"], 40, [2, 3], [5, :after], 1, [LocalJumpError, "unexpected return"], false, true, true, [ArgumentError, "the lambda method requires a literal block"], true]
    , v.cast(RString).slice());
}

test "instance_exec runs a block with another self, keeping its locals; def lands on that object" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\def t
        \\  yield
        \\rescue Exception => e
        \\  [e.class, e.message]
        \\end
        \\class Foo
        \\  def initialize
        \\    @v = 42
        \\  end
        \\  def helper = :helper
        \\  private def secret = :secret
        \\end
        \\class Bar; end
        \\f = Foo.new
        \\g = Foo.new
        \\outer = 10
        \\a = f.instance_exec(1, 2) { |x, y| [self.class, @v, helper, secret, x, y, outer] }
        \\b = f.instance_eval { |o| [o.equal?(self), @v] }
        \\c = f.instance_exec { outer += 1; @w = 5 }
        \\f.instance_exec { def added = :added }
        \\Bar.instance_exec { def cm = :cm }
        \\l = ->(x) { [self.class, x] }
        \\[a, b, c, outer, f.respond_to?(:added), g.respond_to?(:added), Bar.respond_to?(:cm), Bar.new.respond_to?(:cm),
        \\ 5.instance_exec(3) { |x| self + x }, f.instance_exec(7, &l), t { f.instance_exec }, t { f.instance_exec { raise "boom" } }].inspect
    );
    try testing.expectEqualStrings(
        \\[[Foo, 42, :helper, :secret, 1, 2, 10], [true, 42], 5, 11, true, false, true, false, 8, [Foo, 7], [LocalJumpError, "no block given"], [RuntimeError, "boom"]]
    , v.cast(RString).slice());
}

test "Proc.new, Class.new and Module.new build new objects from a block" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `Proc.new` hands back its block, or a copy of it when a subclass asks; an
    // anonymous class or module takes the name of the constant it lands in, and its
    // block runs as its body.
    const v = try vm.evalString(mem,
        \\class MyProc < Proc; end
        \\pr = proc { :x }
        \\mine = MyProc.new(&lambda { |a| a })
        \\Named = Class.new(Array) { def hi = :hi }
        \\Mod = Module.new { |m| def self.who = :mod }
        \\no_block = begin
        \\  Proc.new
        \\rescue ArgumentError => e
        \\  e.message
        \\end
        \\[
        \\  Proc.new { |a, *b| [a, b] }.call(1, 2), Proc.new(&pr).equal?(pr),
        \\  mine.class, mine.lambda?, mine.call(3),
        \\  Named.name, Named.superclass, Named.new.hi, Mod.name, Mod.who,
        \\  Class.new.name, no_block,
        \\].inspect
    );
    try testing.expectEqualStrings("[[1, [2]], true, MyProc, true, 3, \"Named\", Array, :hi, \"Mod\", :mod, nil, \"tried to create Proc object without a block\"]", v.cast(RString).slice());
}

test "define_method follows the caller's private only when it targets the class that scope is open on" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class A; end
        \\class B
        \\  private
        \\  A.define_method(:x) { 1 }
        \\  define_method(:y) { 2 }
        \\end
        \\[A.public_method_defined?(:x), B.private_method_defined?(:y)].inspect
    );
    try testing.expectEqualStrings("[true, true]", v.cast(RString).slice());
}

test "UnboundMethod#source_location and Method#source_location return definition file and line" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\class LocTest
        \\  def self.m; end
        \\  def inst; end
        \\  alias aka inst
        \\  define_method(:dm) { }
        \\end
        \\eval("class LocTest; def eval_m; end; end", nil, "my_eval.rb", 42)
        \\[
        \\  LocTest.method(:m).source_location[1],
        \\  LocTest.instance_method(:inst).source_location[1],
        \\  LocTest.instance_method(:aka).source_location[1],
        \\  LocTest.instance_method(:dm).source_location[1],
        \\  LocTest.instance_method(:eval_m).source_location,
        \\  Array.instance_method(:length).source_location,
        \\].inspect
    );
    try testing.expectEqualStrings("[2, 3, 3, 5, [\"my_eval.rb\", 42], nil]", v.cast(RString).slice());
}

test "UnboundMethod#bind_call called from native code binds its first argument" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const pair = try vm.evalString(mem,
        \\class NativeBindCall; def m(*a) = [self.class, a]; end
        \\[NativeBindCall.instance_method(:m), NativeBindCall.new]
    );
    const rt = vm.runtime();
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.hold(RArray, pair);
    const bind_call = try rt.intern("bind_call");
    const inspect = try rt.intern("inspect");

    const res = try rt.funcall(try held.ptr().get(0), bind_call, &.{ try held.ptr().get(1), Value.fromInt(1) });
    const s = try rt.funcall(res, inspect, &.{});
    try testing.expectEqualStrings("[NativeBindCall, [1]]", s.cast(RString).slice());
    try testing.expectError(error.RubyException, rt.funcall(try held.ptr().get(0), bind_call, &.{}));
    try testing.expectError(error.RubyException, rt.funcall(try held.ptr().get(0), bind_call, &.{Value.fromInt(1)}));
}
