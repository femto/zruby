const std = @import("std");
const encoding = @import("../../encoding.zig");
const regexp = @import("../../regexp.zig");
pub const Value = @import("../../value.zig").Value;
const function_mod = @import("../../frontend/function.zig");
const Function = function_mod.Function;
const Interval = function_mod.Interval;
const BasicBlock = @import("../../frontend/basic_block.zig").BasicBlock;
const ir = @import("../../frontend/ir.zig");
const Insn = ir.InstructionListNode;
const parcopy = @import("../../utils/parcopy.zig");
const UnionFind = @import("../../utils/union_find.zig").UnionFind;
const regalloc = @import("../regalloc.zig");
const primitive = @import("../../primitive.zig");
const CatchEntry = @import("../../iseq.zig").CatchEntry;
const source = @import("../../source.zig");
const object = @import("../../object.zig");
const OriginId = source.OriginId;

pub const Reg = u16;

pub const Slot = u16;

pub const num_regs: Reg = 16;
pub const reload_a: Reg = num_regs;
pub const reload_b: Reg = num_regs + 1;
pub const reload_c: Reg = num_regs + 2;
pub const ret_scratch: Reg = reload_a;
pub const parcopy_spare: Reg = reload_b;
pub const blk_transfer: Reg = reload_c;

pub const total_regs: Reg = num_regs + 3;

comptime {
    std.debug.assert(blk_transfer == total_regs - 1);
}

const reload_regs = [_]Reg{ reload_a, reload_b, reload_c };

pub const max_args: u8 = 8; // including the receiver
pub const ret: Reg = 0;

pub fn argWindow(argc: u8) regalloc.RegSet {
    const n: u6 = @intCast(@min(argc, max_args));
    return ((@as(regalloc.RegSet, 1) << n) - 1) | (@as(regalloc.RegSet, 1) << ret);
}

pub fn regRange(first: u8, len: u8) regalloc.RegSet {
    if (len == 0 or first >= max_args) return 0;
    const n: u6 = @intCast(@min(len, max_args - first));
    return ((@as(regalloc.RegSet, 1) << n) - 1) << @intCast(first);
}

pub fn arg(index: u8) Reg {
    std.debug.assert(index < max_args);
    return index;
}

comptime {
    std.debug.assert(max_args <= num_regs);
}

pub const Target = u32;

pub const unresolved: Target = std.math.maxInt(Target);

pub const Frame = struct {
    slots: Slot,
    preserved: []const Reg,
};

pub const Location = union(enum) {
    vreg: u32,
    preg: Reg,
    slot: Slot,

    pub fn fromReg(r: Reg) Location {
        return .{ .preg = r };
    }

    pub fn eql(a: Location, b: Location) bool {
        return std.meta.eql(a, b);
    }

    pub fn order(a: Location, b: Location) std.math.Order {
        const tags = std.math.order(@backingInt(a), @backingInt(b));
        if (tags != .eq) return tags;
        return switch (a) {
            .vreg => |x| std.math.order(x, b.vreg),
            .preg => |x| std.math.order(x, b.preg),
            .slot => |x| std.math.order(x, b.slot),
        };
    }
};

pub fn BlockOpOf(comptime R: type) type {
    return struct {
        dst: R,
        src: R,
    };
}

pub const BlockOp = BlockOpOf(Reg);

pub const Immediate = union(enum) {
    imm: Value,
    str: Str,
    big: Big,
    /// Boxed Float literal when it doesn't fit in a flonum.
    float: f64,
    encoding: encoding.Index,
    regexp: Re,
    array: []const ir.ConstElem,
    range: ir.ConstRange,
    class: []const u8,
    method: []const u8,

    pub const Str = struct { bytes: []const u8, enc: encoding.Enc };
    pub const Big = struct { digits: []const u64, negative: bool };
    pub const Re = struct { bytes: []const u8, enc: encoding.Enc, options: regexp.Options };

    pub fn eql(self: Immediate, other: Immediate) bool {
        return switch (self) {
            .imm => |v| other == .imm and other.imm == v,
            .str => |b| other == .str and other.str.enc == b.enc and std.mem.eql(u8, other.str.bytes, b.bytes),
            .big => |b| other == .big and other.big.negative == b.negative and std.mem.eql(u64, other.big.digits, b.digits),
            .float => |d| other == .float and @as(u64, @bitCast(other.float)) == @as(u64, @bitCast(d)),
            .encoding => |e| other == .encoding and other.encoding == e,
            .regexp => |r| other == .regexp and other.regexp.enc == r.enc and
                std.meta.eql(other.regexp.options, r.options) and
                std.mem.eql(u8, other.regexp.bytes, r.bytes),
            .array => |a| blk: {
                if (other != .array or other.array.len != a.len) break :blk false;
                for (a, other.array) |x, y| if (!x.eql(y)) break :blk false;
                break :blk true;
            },
            .range => |r| other == .range and std.meta.eql(other.range, r),
            .class => |n| other == .class and std.mem.eql(u8, other.class, n),
            .method => |n| other == .method and std.mem.eql(u8, other.method, n),
        };
    }

    pub fn hash(self: Immediate) u64 {
        var h = std.hash.Wyhash.init(@backingInt(std.meta.activeTag(self)));
        switch (self) {
            .imm => |v| h.update(std.mem.asBytes(&v)),
            .str => |b| h.update(b.bytes),
            .big => |b| h.update(std.mem.sliceAsBytes(b.digits)),
            .float => |d| h.update(std.mem.asBytes(&d)),
            .encoding => |e| h.update(std.mem.asBytes(&e)),
            .regexp => |r| h.update(r.bytes),
            .array => |a| {
                const len: u64 = a.len;
                h.update(std.mem.asBytes(&len));
                for (a) |el| el.hash(&h);
            },
            .range => |r| {
                h.update(std.mem.asBytes(&r.begin));
                h.update(std.mem.asBytes(&r.end));
                h.update(&.{@intFromBool(r.exclude)});
            },
            .class, .method => |n| h.update(n),
        }
        return h.final();
    }

    pub const HashContext = struct {
        pub fn hash(_: HashContext, k: Immediate) u64 {
            return k.hash();
        }
        pub fn eql(_: HashContext, a: Immediate, b: Immediate) bool {
            return a.eql(b);
        }
    };
};

pub const CmpKind = enum { lt, lte, gt, gte };

pub const BinOpKind = enum(u4) {
    add,
    sub,
    mul,
    div,
    mod,
    bitand,
    bitor,
    bitxor,
    shl,
    shr,
    lt,
    le,
    gt,
    ge,
    eq,
    neq,

    pub fn fromName(name: []const u8) ?BinOpKind {
        return switch (name.len) {
            1 => switch (name[0]) {
                '+' => .add,
                '-' => .sub,
                '*' => .mul,
                '/' => .div,
                '%' => .mod,
                '&' => .bitand,
                '|' => .bitor,
                '^' => .bitxor,
                '<' => .lt,
                '>' => .gt,
                else => null,
            },
            2 => if (std.mem.eql(u8, name, "<<"))
                .shl
            else if (std.mem.eql(u8, name, ">>"))
                .shr
            else if (std.mem.eql(u8, name, "<="))
                .le
            else if (std.mem.eql(u8, name, ">="))
                .ge
            else if (std.mem.eql(u8, name, "=="))
                .eq
            else if (std.mem.eql(u8, name, "!="))
                .neq
            else
                null,
            else => null,
        };
    }

    pub fn methodName(self: BinOpKind) []const u8 {
        return switch (self) {
            .add => "+",
            .sub => "-",
            .mul => "*",
            .div => "/",
            .mod => "%",
            .bitand => "&",
            .bitor => "|",
            .bitxor => "^",
            .shl => "<<",
            .shr => ">>",
            .lt => "<",
            .le => "<=",
            .gt => ">",
            .ge => ">=",
            .eq => "==",
            .neq => "!=",
        };
    }
};

pub fn GlobalReadOf(comptime R: type) type {
    return struct { dst: R, name: []const u8 };
}

pub const GlobalRead = GlobalReadOf(Reg);

pub const LirInsn = LirInsnOf(Reg);
pub const VLirInsn = LirInsnOf(Location);

pub fn LirInsnOf(comptime R: type) type {
    return union(enum) {
        const Self = @This();

        alen: struct { dst: R, src: R },
        ldrealcls: struct { dst: R, src: R },
        mov: struct { dst: R, src: R },
        ldrslot: struct { dst: R, slot: Slot },
        strslot: struct { slot: Slot, src: R },
        ldrcref: struct { dst: R },
        ldrself: struct { dst: R },
        ldrfrozencore: struct { dst: R },
        ldrrootcbase: struct { dst: R },
        ldrblock: struct { dst: R, maybe_bmethod: bool = false },

        ldrimm: struct { dst: R, val: Immediate },
        dup: struct { dst: R, src: R, layout: object.Layout },
        toregexp: struct { dst: R, src: R, options: regexp.Options, enc: ?encoding.Enc = null },
        anytostring: struct { dst: R, recv: R, str: R },
        concatstring: struct { dst: R, lhs: R, rhs: R, ascii_enc: ?encoding.Enc = null },
        ldrsym: struct { dst: R, name: []const u8 },
        ldrconst: struct { dst: R, owner: R, name: []const u8 },
        defined: struct { dst: R, on: R, caller: R, what: []const u8, kind: ir.DefinedKind },
        strconst: struct { owner: R, name: []const u8, src: R },
        ldrcbase: struct { dst: R, cref: R },
        tst: struct { dst: R, src: R },
        gte: struct { dst: R, lhs: R, rhs: R },
        gt: struct { dst: R, lhs: R, rhs: R },
        lte: struct { dst: R, lhs: R, rhs: R },
        lt: struct { dst: R, lhs: R, rhs: R },
        not: struct { dst: R, src: R },
        intern: struct { dst: R, src: R },
        allocate: struct { dst: R, src: R },
        eql: struct { dst: R, lhs: R, rhs: R },
        istype: struct { dst: R, src: R, class: ?R = null, types: object.TypeSet },
        isbuiltin: struct { dst: R, recv: R, name: []const u8, owner: ir.BuiltinOwner },
        bindtype: struct { obj: R, class: ?R = null, atoms: object.TypeSet, index: u8, count: u8 },
        checktype: struct { dst: R, src: R, types: object.TypeSet },
        checkcmp: struct { dst: R, src: R, lhs: R, rhs: R },
        checkenc: struct { dst: R, src: R, other: R },
        checkdecl: struct { dst: R, src: R, class: ?R, bound_type: ?R = null, types: object.TypeSet },
        add: struct { dst: R, lhs: R, rhs: R },
        sub: struct { dst: R, lhs: R, rhs: R },
        mul: struct { dst: R, lhs: R, rhs: R },
        div: struct { dst: R, lhs: R, rhs: R },
        mod: struct { dst: R, lhs: R, rhs: R },
        bitand: struct { dst: R, lhs: R, rhs: R },
        bitor: struct { dst: R, lhs: R, rhs: R },
        bitxor: struct { dst: R, lhs: R, rhs: R },
        shl: struct { dst: R, lhs: R, rhs: R },
        shr: struct { dst: R, lhs: R, rhs: R },
        satadd: struct { dst: R, src: R, imm: i16 },
        addi: struct { dst: R, src: R, imm: i16 },
        subi: struct { dst: R, src: R, imm: i16 },
        fixsign: struct { dst: R, src: R },
        defmethod: struct { name: []const u8, child: u16 },
        defsmethod: struct { recv: R, cref: R, name: []const u8, child: u16 },
        defmodule: struct { cbase: R, cref: R, name: []const u8, child: u16 },
        defclass: struct { cbase: R, cref: R, super: R, name: []const u8, child: u16 },
        defsclass: struct { recv: R, cref: R, child: u16 },

        makeblock: struct { dst: R, self: R, cref: R, ep: R, child: u16 },
        escape_env: struct { dst: R, cur: R },
        escape_block: struct { dst: R, cur: R },
        checkblock: BlockOpOf(R),
        ldrblockself: BlockOpOf(R),
        invokeblock: struct { argc: u8, pair: bool, splat: bool = false, kwsplat: bool = false, saved: u16 = 0 },

        /// Receiver in `arg(0)`, arguments in `arg(1)..`, block in `blk_transfer`, result in `ret`.
        call: struct { name: []const u8, argc: u8, has_block: bool = false, self_call: bool = true, super: bool = false, has_splat: bool = false, has_forward: bool = false, has_kwsplat: bool = false, dispatch: bool = false, vcall: bool = false, kw_names: []const []const u8 = &.{}, saved: u16 = 0, static: ?[]const u8 = null, final: ?[]const u8 = null, simple: bool = false, recv_self: bool = false },

        pushregs: RegMask,
        popregs: RegMask,

        pushframe: Frame,
        popframe: Frame,

        jump: struct { target: Target },
        brif: struct { cond: R, truthy: Target, falsy: Target },
        brcmp: struct { kind: CmpKind, lhs: R, rhs: R, truthy: Target, falsy: Target },
        brcmpi: struct { kind: CmpKind, lhs: R, imm: i8, truthy: Target, falsy: Target },
        leave: struct { src: R },
        throw: struct { src: R, kind: ir.ThrowKind },

        /// `depth == 0` is this frame's env base; `depth > 0` walks `RBlock.ep`.
        ldrep: struct { dst: R, depth: u16 },
        ldrlocal: struct { dst: R, ep: R, offset: u16 },
        strlocal: struct { ep: R, offset: u16, src: R },
        ldrexc: struct { dst: R },
        strexc: struct { src: R },
        newhash: struct { dst: R, size: R },
        newarray: struct { dst: R, size: R },
        newrange: struct { dst: R, begin: R, end: R, exclude: bool },
        aset: Store,
        aget: struct { dst: R, recv: R, key: R },
        ashl: struct { recv: R, value: R },
        hset: Store,
        hget: Fetch,
        cset: struct { recv: R, key: R, value: R, saved: u16 = 0 },
        cget: struct { dst: R, recv: R, key: R, saved: u16 = 0 },
        cgeti: struct { dst: R, recv: R, imm: u8, saved: u16 = 0 },
        isa: struct { dst: R, recv: R, mod: R, kind_of: bool = false, saved: u16 = 0 },
        binop: struct { dst: R, lhs: R, rhs: R, kind: BinOpKind, saved: u16 = 0 },
        binopi: struct { dst: R, lhs: R, imm: u8, kind: BinOpKind, saved: u16 = 0 },
        alias: struct { cref: R, new_name: R, old_name: R, lock: function_mod.Lock = .none },
        strivar: struct { recv: R, name: []const u8, src: R },
        ldrivar: struct { dst: R, recv: R, name: []const u8 },
        ldrboundtype: struct { dst: R, recv: R, index: u8 },
        ldrselfboundtype: struct { dst: R, index: u8 },
        /// `strivar` and `ldrivar` on the frame's `self`.
        strselfivar: struct { name: []const u8, src: R },
        ldrselfivar: struct { dst: R, name: []const u8 },
        strclsivar: struct { recv: R, name: []const u8, src: R },
        ldrclsivar: struct { dst: R, recv: R, name: []const u8 },
        invokebuiltin: struct { index: u16, argc: u8, saved: u16 = 0 },
        strglobal: struct { name: []const u8, src: R },
        ldrglobal: GlobalReadOf(R),
        /// A global each Ractor has its own copy of, so the read never raises.
        ldrrglobal: GlobalReadOf(R),
        pusharg: struct { src: R },
        pushcount: struct { count: u16 },
        ldrarg: struct { dst: R, back: u16 },
        /// `dynamic` drops overflow arguments pushed by the VM at a splat call.
        dropargs: struct { count: u16, dynamic: bool = false },
        ldrlayout: struct { dst: R },
        paramgiven: struct { dst: R, src: R },
        gather_rest: struct { dst: R, first: u16, layout: R },

        pub const Store = struct { recv: R, key: R, value: R };
        pub const RegMask = struct { mask: u16 };
        pub const Fetch = struct { recv: R, key: R, saved: u16 = 0 };

        fn fromReg(r: Reg) R {
            return if (R == Reg) r else .{ .preg = r };
        }

        pub fn savedMask(self: Self) u16 {
            return switch (self) {
                inline .call, .invokeblock, .invokebuiltin, .hget, .cset, .cget, .cgeti, .isa, .binop, .binopi => |x| x.saved,
                else => 0,
            };
        }

        // Get the regs a particular insn is working with.  If the instruction is just
        // moving regs around (mov, spill/reload/push/pop) then it returns null
        pub fn regOps(insn: Self) ?OperandList(R) {
            return switch (insn) {
                .mov, .ldrslot, .strslot, .ldrarg, .pushregs, .popregs => null,
                else => insn.operands(),
            };
        }

        pub fn operands(insn: Self) OperandList(R) {
            var op: OperandList(R) = .{};
            switch (insn) {
                .pushregs, .popregs, .pushframe, .popframe, .jump, .dropargs, .pushcount, .defmethod => {},

                .mov => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .ldrslot => |x| op.writes(x.dst),
                .strslot => |x| op.read(x.src),
                .ldrarg => |x| op.writes(x.dst),

                inline .alen, .ldrealcls => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .alias => |x| {
                    op.read(x.cref);
                    op.read(x.new_name);
                    op.read(x.old_name);
                },
                .aset, .hset => |x| {
                    op.read(x.recv);
                    op.read(x.key);
                    op.read(x.value);
                },
                .aget => |x| {
                    op.read(x.recv);
                    op.read(x.key);
                    op.writes(x.dst);
                },
                .ashl => |x| {
                    op.read(x.recv);
                    op.read(x.value);
                },
                .hget => |x| {
                    op.read(x.recv);
                    op.read(x.key);
                    op.writes(fromReg(ret));
                },
                .cget => |x| {
                    op.read(x.recv);
                    op.read(x.key);
                    op.writes(x.dst);
                },
                .cgeti => |x| {
                    op.read(x.recv);
                    op.writes(x.dst);
                },
                .isa => |x| {
                    op.read(x.recv);
                    op.read(x.mod);
                    op.writes(x.dst);
                },
                .binop => |x| {
                    op.read(x.lhs);
                    op.read(x.rhs);
                    op.writes(x.dst);
                },
                .binopi => |x| {
                    op.read(x.lhs);
                    op.writes(x.dst);
                },
                .cset => |x| {
                    op.read(x.recv);
                    op.read(x.key);
                    op.read(x.value);
                },
                .strconst => |x| {
                    op.read(x.owner);
                    op.read(x.src);
                },
                .strivar => |x| {
                    op.read(x.recv);
                    op.read(x.src);
                },
                .strclsivar => |x| {
                    op.read(x.recv);
                    op.read(x.src);
                },
                .ldrclsivar => |x| {
                    op.read(x.recv);
                    op.writes(x.dst);
                },
                .ldrivar => |x| {
                    op.read(x.recv);
                    op.writes(x.dst);
                },
                .isbuiltin => |x| {
                    op.read(x.recv);
                    op.writes(x.dst);
                },
                .bindtype => |x| {
                    op.read(x.obj);
                    if (x.class) |k| op.read(k);
                },
                .strglobal => |x| op.read(x.src),
                .strselfivar => |x| op.read(x.src),
                .ldrselfivar => |x| op.writes(x.dst),
                .strlocal => |x| {
                    op.read(x.ep);
                    op.read(x.src);
                },
                .defsmethod => |x| {
                    op.read(x.recv);
                    op.read(x.cref);
                },
                .brif => |x| op.read(x.cond),
                .brcmp => |x| {
                    op.read(x.lhs);
                    op.read(x.rhs);
                },
                .brcmpi => |x| op.read(x.lhs),
                .leave => |x| op.read(x.src),
                .throw => |x| op.read(x.src),
                .strexc => |x| op.read(x.src),
                .pusharg => |x| op.read(x.src),
                .ldrconst => |x| {
                    op.read(x.owner);
                    op.writes(x.dst);
                },
                .defined => |x| {
                    op.read(x.on);
                    op.read(x.caller);
                    op.writes(x.dst);
                },
                .ldrcbase => |x| {
                    op.read(x.cref);
                    op.writes(x.dst);
                },
                .tst => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .not => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .intern => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .allocate => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .istype => |x| {
                    op.read(x.src);
                    if (x.class) |k| op.read(k);
                    op.writes(x.dst);
                },
                .checktype => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .checkcmp => |x| {
                    op.read(x.src);
                    op.read(x.lhs);
                    op.read(x.rhs);
                    op.writes(x.dst);
                },
                .checkenc => |x| {
                    op.read(x.src);
                    op.read(x.other);
                    op.writes(x.dst);
                },
                .checkdecl => |x| {
                    op.read(x.src);
                    if (x.class) |k| op.read(k);
                    if (x.bound_type) |t| op.read(t);
                    op.writes(x.dst);
                },
                .ldrboundtype => |x| {
                    op.read(x.recv);
                    op.writes(x.dst);
                },
                .ldrselfboundtype => |x| op.writes(x.dst),
                .fixsign => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .paramgiven => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                inline .satadd, .addi, .subi => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .dup => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                .toregexp => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                inline .checkblock, .ldrblockself => |x| {
                    op.read(x.src);
                    op.writes(x.dst);
                },
                inline .eql, .gte, .gt, .lte, .lt, .add, .sub, .mul, .div, .mod, .bitand, .bitor, .bitxor, .shl, .shr => |x| {
                    op.read(x.lhs);
                    op.read(x.rhs);
                    op.writes(x.dst);
                },
                .concatstring => |x| {
                    op.read(x.lhs);
                    op.read(x.rhs);
                    op.writes(x.dst);
                },
                .anytostring => |x| {
                    op.read(x.recv);
                    op.read(x.str);
                    op.writes(x.dst);
                },
                .newhash => |x| {
                    op.read(x.size);
                    op.writes(x.dst);
                },
                .newarray => |x| {
                    op.read(x.size);
                    op.writes(x.dst);
                },
                .newrange => |x| {
                    op.read(x.begin);
                    op.read(x.end);
                    op.writes(x.dst);
                },
                .ldrlocal => |x| {
                    op.read(x.ep);
                    op.writes(x.dst);
                },
                .makeblock => |x| {
                    op.read(x.self);
                    op.read(x.cref);
                    op.read(x.ep);
                    op.writes(x.dst);
                },
                .escape_env => |x| {
                    op.read(x.cur);
                    op.writes(x.dst);
                },
                .escape_block => |x| {
                    op.read(x.cur);
                    op.writes(x.dst);
                },

                .defmodule => |x| {
                    op.read(x.cbase);
                    op.read(x.cref);
                    op.writes(fromReg(ret));
                },
                .defclass => |x| {
                    op.read(x.cbase);
                    op.read(x.cref);
                    op.read(x.super);
                    op.writes(fromReg(ret));
                },
                .defsclass => |x| {
                    op.read(x.recv);
                    op.read(x.cref);
                    op.writes(fromReg(ret));
                },

                inline .ldrimm,
                .ldrsym,
                .ldrcref,
                .ldrself,
                .ldrfrozencore,
                .ldrrootcbase,
                .ldrblock,
                .ldrexc,
                .ldrglobal,
                .ldrrglobal,
                .ldrep,
                .ldrlayout,
                => |x| op.writes(x.dst),

                .call => |x| {
                    op.readArgs(@intFromBool(x.recv_self), @intCast(@min(x.argc, max_args)));
                    if (x.has_block) op.read(fromReg(blk_transfer));
                    op.writes(fromReg(ret));
                },
                .invokeblock => |x| {
                    op.readArgs(0, x.argc);
                    op.read(fromReg(blk_transfer));
                    op.writes(fromReg(ret));
                },
                .invokebuiltin => |x| {
                    op.readArgs(0, x.argc);
                    op.writes(fromReg(ret));
                },
                .gather_rest => |x| {
                    op.readArgs(@intCast(x.first), max_args);
                    op.read(x.layout);
                    op.writes(x.dst);
                },
            }
            return op;
        }

        pub fn reenters(self: Self) bool {
            return switch (self) {
                .invokebuiltin => |x| primitive.all_table[x.index].reenters,
                .call,
                .invokeblock,
                .hget,
                .cset,
                .cget,
                .cgeti,
                .isa,
                .binop,
                .binopi,
                .defclass,
                .defsclass,
                .defmodule,
                .defmethod,
                .defsmethod,
                .alias,
                => true,
                else => false,
            };
        }

        pub fn clobbered(self: Self) regalloc.RegSet {
            if (self.reenters()) return regalloc.all_regs;
            return switch (self) {
                .invokebuiltin => |x| argWindow(x.argc),
                else => 0,
            };
        }
    };
}

pub const LirBlock = struct {
    id: u32,
    entry: bool = false,
    from: u64 = 0,
    to: u64 = 0,
    preds: std.ArrayList(u32) = .empty,
    succs: std.ArrayList(u32) = .empty,
    catch_handler: ?u32 = null,
    is_ensure_pad: bool = false,
    insns: std.ArrayList(VLirInsn) = .empty,
    origins: std.ArrayList(OriginId) = .empty,

    pub fn deinit(self: *LirBlock, mem: std.mem.Allocator) void {
        self.preds.deinit(mem);
        self.succs.deinit(mem);
        self.insns.deinit(mem);
        self.origins.deinit(mem);
    }
};

pub const VLirFunction = struct {
    blocks: []LirBlock,
    vreg_count: u32 = 0,
    insn_count: u64 = 0,
    env_base: Slot = 0,

    pub const Liveness = struct {
        blocks: []BlockLiveness,
        is_handler: []bool,

        pub fn deinit(self: *Liveness, mem: std.mem.Allocator) void {
            for (self.blocks) |*b| b.deinit(mem);
            mem.free(self.blocks);
            mem.free(self.is_handler);
        }

        pub fn verifyHandlerLiveIn(self: *const Liveness, intervals: []const Interval) !void {
            for (self.blocks, self.is_handler) |bl, is_h| {
                if (!is_h) continue;
                var it = bl.live_in.iterator(.{});
                while (it.next()) |v| {
                    if (intervals[v].spill_slot == null) return error.HandlerLiveInNotSpilled;
                }
            }
        }
    };

    pub const Intervals = struct {
        intervals: []Interval,
        call_sites: []const regalloc.CallSite,

        pub fn deinit(self: *Intervals, mem: std.mem.Allocator) void {
            for (self.intervals) |*iv| iv.deinit(mem);
            mem.free(self.intervals);
            mem.free(self.call_sites);
        }
    };

    pub fn fromHir(mem: std.mem.Allocator, func: *Function) !VLirFunction {
        try verifyParamPrologue(func);

        const arena = func.arena.allocator();
        const sealed = func.trusted or func.sealed;
        const fusion = try Fusion.plan(arena, func.blocks, func.insn_count, sealed);

        const vregs = try mem.alloc(?Location, func.insn_count);
        defer mem.free(vregs);
        @memset(vregs, null);

        var blocks: std.ArrayList(LirBlock) = .empty;
        errdefer {
            for (blocks.items) |*b| b.deinit(mem);
            blocks.deinit(mem);
        }
        try blocks.ensureTotalCapacity(mem, func.blocks.len);

        for (func.blocks) |b| {
            if (b.name >= func.blocks.len) return error.BlockNamesNotNormalized;
            blocks.appendAssumeCapacity(.{
                .id = @intCast(b.name),
                .entry = b.entry,
                .catch_handler = if (b.handler) |h| @intCast(h.name) else null,
                .is_ensure_pad = b.is_ensure_pad,
            });
        }

        var lower: VLirLower = .{
            .mem = mem,
            .arena = arena,
            .func = func,
            .sealed = sealed,
            .fusion = &fusion,
            .vregs = vregs,
            .blocks = &blocks,
        };

        const VMove = parcopy.RegisterCopy(Location);
        const tail = try mem.alloc(?[]VMove, func.blocks.len);
        defer mem.free(tail);
        @memset(tail, null);

        const head = try mem.alloc(?[]VMove, func.blocks.len);
        defer mem.free(head);
        @memset(head, null);

        var stubs: std.ArrayList(VStub) = .empty;
        defer stubs.deinit(mem);

        for (func.blocks) |s| {
            var phis = s.phiIter();
            if (phis.next() == null) continue;

            for (s.predecessors.items, 0..) |p, pi| {
                const copies = try lower.edgeCopies(s, pi);
                if (copies.len == 0) continue;

                if (p.successorCount() == 1) {
                    tail[p.name] = copies;
                } else if (s.predecessors.items.len == 1) {
                    head[s.name] = copies;
                } else {
                    const id: u32 = @intCast(blocks.items.len);
                    try blocks.append(mem, .{ .id = id });
                    try stubs.append(mem, .{
                        .from = @intCast(p.name),
                        .to = @intCast(s.name),
                        .id = id,
                        .copies = copies,
                    });
                }
            }
        }
        lower.stubs = stubs.items;

        for (func.blocks) |b| {
            const lb_idx: usize = @intCast(b.name);
            const first_origin = b.firstOrigin();

            if (head[b.name]) |copies| {
                try lower.emitParallel(lb_idx, first_origin, copies);
            }

            var it = b.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                try lower.lowerInsn(lb_idx, insn, b, tail);
            }
        }

        for (stubs.items) |stub| {
            const origin = func.blocks[stub.from].terminatorOrigin();
            try lower.emitParallel(stub.id, origin, stub.copies);
            try lower.emit(stub.id, origin, .{ .jump = .{ .target = stub.to } });
        }

        // Wire `preds` and `succs` from the lowered terminators (including stubs).
        for (blocks.items) |*b| {
            if (b.insns.items.len == 0) continue;
            switch (b.insns.items[b.insns.items.len - 1]) {
                .jump => |x| {
                    const t: u32 = @intCast(x.target);
                    try b.succs.append(mem, t);
                    try blocks.items[t].preds.append(mem, b.id);
                },
                inline .brif, .brcmp, .brcmpi => |x| {
                    const t: u32 = @intCast(x.truthy);
                    const f: u32 = @intCast(x.falsy);
                    try b.succs.append(mem, t);
                    try blocks.items[t].preds.append(mem, b.id);
                    if (f != t) {
                        try b.succs.append(mem, f);
                        try blocks.items[f].preds.append(mem, b.id);
                    }
                },
                else => {},
            }
        }

        var vlir: VLirFunction = .{
            .blocks = try blocks.toOwnedSlice(mem),
            .vreg_count = lower.vreg_count,
            .env_base = func.envSize(),
        };
        _ = vlir.numberInsns();
        return vlir;
    }

    pub fn deinit(self: *VLirFunction, mem: std.mem.Allocator) void {
        for (self.blocks) |*b| b.deinit(mem);
        mem.free(self.blocks);
    }

    pub fn newVReg(self: *VLirFunction) Location {
        const id = self.vreg_count;
        self.vreg_count += 1;
        return .{ .vreg = id };
    }

    /// Number instructions by 2 (even positions, Wimmer §2.5). Each block
    /// reserves `b.from` as its label slot so `b.from < b.to` even when empty,
    /// and instruction `i` sits at `b.from + 2 + i * 2`.
    pub fn numberInsns(self: *VLirFunction) u64 {
        var pos: u64 = 0;
        for (self.blocks) |*b| {
            b.from = pos;
            pos += 2;
            pos += @as(u64, b.insns.items.len) * 2;
            b.to = pos;
        }
        self.insn_count = pos;
        return pos;
    }

    pub fn analyze(self: *const VLirFunction, mem: std.mem.Allocator) !Liveness {
        const n = self.blocks.len;
        const blocks = try mem.alloc(BlockLiveness, n);
        var init_count: usize = 0;
        errdefer {
            for (blocks[0..init_count]) |*b| b.deinit(mem);
            mem.free(blocks);
        }

        const is_handler = try mem.alloc(bool, n);
        errdefer mem.free(is_handler);
        @memset(is_handler, false);

        for (self.blocks, 0..) |b, i| {
            if (b.catch_handler) |h| is_handler[h] = true;
            blocks[i] = .{
                .gen = try BitMap.initEmpty(mem, self.vreg_count),
                .kill = try BitMap.initEmpty(mem, self.vreg_count),
                .live_in = try BitMap.initEmpty(mem, self.vreg_count),
            };
            init_count = i + 1;

            for (b.insns.items) |insn| {
                const ops = insn.operands();
                for (ops.reads()) |loc| {
                    if (loc == .vreg and !blocks[i].kill.isSet(loc.vreg)) {
                        blocks[i].gen.set(loc.vreg);
                    }
                }
                if (ops.write) |loc| {
                    if (loc == .vreg) blocks[i].kill.set(loc.vreg);
                }
            }
        }

        var live_out = try BitMap.initEmpty(mem, self.vreg_count);
        defer live_out.deinit(mem);
        var next_in = try BitMap.initEmpty(mem, self.vreg_count);
        defer next_in.deinit(mem);

        var changed = true;
        while (changed) {
            changed = false;
            var block_idx = n;
            while (block_idx > 0) {
                block_idx -= 1;
                const b = &self.blocks[block_idx];
                live_out.unsetAll();
                for (b.succs.items) |s| live_out.setUnion(blocks[s].live_in);
                if (b.catch_handler) |h| live_out.setUnion(blocks[h].live_in);

                // next_in = gen | (live_out \ kill)
                next_in.unsetAll();
                next_in.setUnion(live_out);
                next_in.setIntersection(blocks[block_idx].kill);
                live_out.toggleSet(next_in);
                live_out.setUnion(blocks[block_idx].gen);

                if (!live_out.eql(blocks[block_idx].live_in)) {
                    blocks[block_idx].live_in.unsetAll();
                    blocks[block_idx].live_in.setUnion(live_out);
                    changed = true;
                }
            }
        }

        return .{ .blocks = blocks, .is_handler = is_handler };
    }

    pub fn buildIntervals(
        self: *const VLirFunction,
        mem: std.mem.Allocator,
        liveness: *const Liveness,
    ) !Intervals {
        const intervals = try mem.alloc(Interval, self.vreg_count);
        errdefer {
            for (intervals) |*iv| iv.deinit(mem);
            mem.free(intervals);
        }
        for (intervals, 0..) |*iv, i| iv.* = Interval.empty(i);

        // Unwinding restores no registers, so values live into a catch handler must spill.
        for (liveness.blocks, liveness.is_handler) |bl, is_h| {
            if (!is_h) continue;
            var it = bl.live_in.iterator(.{});
            while (it.next()) |v| intervals[v].must_spill = true;
        }

        // Collect fixed-register hints in forward order so entry parameter moves win.
        for (self.blocks) |b| {
            for (b.insns.items) |insn| {
                if (insn != .mov) continue;
                const m = insn.mov;
                if (m.dst == .vreg and m.src == .preg and m.src.preg < num_regs) {
                    if (intervals[m.dst.vreg].hint == null) intervals[m.dst.vreg].hint = m.src.preg;
                } else if (m.src == .vreg and m.dst == .preg and m.dst.preg < num_regs) {
                    if (intervals[m.src.vreg].hint == null) intervals[m.src.vreg].hint = m.dst.preg;
                }
            }
        }

        var call_sites: std.ArrayList(regalloc.CallSite) = .empty;
        errdefer call_sites.deinit(mem);

        var live = try BitMap.initEmpty(mem, self.vreg_count);
        defer live.deinit(mem);

        var block_idx = self.blocks.len;
        while (block_idx > 0) {
            block_idx -= 1;
            const b = &self.blocks[block_idx];
            live.unsetAll();
            for (b.succs.items) |s| live.setUnion(liveness.blocks[s].live_in);
            if (b.catch_handler) |h| live.setUnion(liveness.blocks[h].live_in);

            var lit = live.iterator(.{});
            while (lit.next()) |v| try intervals[v].addRange(mem, b.from, b.to);

            var insn_idx = b.insns.items.len;
            while (insn_idx > 0) {
                insn_idx -= 1;
                const insn = b.insns.items[insn_idx];
                const op_id = b.from + 2 + @as(u64, insn_idx) * 2;

                const ops = insn.operands();
                const clobbers = insnClobbers(insn);
                if (clobbers != 0) {
                    const def: ?ir.InstructionId = if (ops.write) |w| (if (w == .vreg) w.vreg else null) else null;
                    try call_sites.append(mem, .{ .pos = op_id, .clobbers = clobbers, .def = def });
                }
                if (ops.write) |loc| {
                    if (loc == .vreg) {
                        const iv = &intervals[loc.vreg];
                        try iv.setFrom(mem, op_id);
                        live.unset(loc.vreg);
                        try iv.addUse(mem, .{ .pos = op_id });
                    }
                }

                for (ops.reads()) |loc| {
                    if (loc == .vreg) {
                        try intervals[loc.vreg].addRange(mem, b.from, op_id);
                        live.set(loc.vreg);
                        try intervals[loc.vreg].addUse(mem, .{ .pos = op_id });
                    }
                }
            }
        }

        for (intervals) |*iv| {
            std.mem.reverse(Interval.Range, iv.ranges.items);
            std.mem.reverse(Interval.UsePos, iv.uses.items);
        }

        return .{
            .intervals = intervals,
            .call_sites = try call_sites.toOwnedSlice(mem),
        };
    }

    pub fn rewrite(
        self: *const VLirFunction,
        mem: std.mem.Allocator,
        func: *Function,
        intervals: []Interval,
        spill_slots: u64,
        save_sets: regalloc.SaveSets,
    ) !Compiled {
        for (intervals) |*iv| {
            if (iv.assigned) |reg| std.debug.assert(reg < num_regs);
        }

        const arena = func.arena.allocator();
        const layout: Layout = .{
            .intervals = intervals,
            .env_base = self.env_base,
        };
        const frame: Frame = .{
            .slots = std.math.cast(Slot, @as(u64, self.env_base) + spill_slots) orelse
                return error.FrameTooLarge,
            .preserved = &.{},
        };

        var out = LirAssembler.init(layout, frame, arena, save_sets);
        defer out.deinit(mem);

        const est_insns = self.insn_count / 2;
        try out.insns.ensureTotalCapacity(mem, est_insns);
        try out.origins.ensureTotalCapacity(mem, est_insns);
        if (check) try out.symbols.ensureTotalCapacity(mem, est_insns);

        const positions = try mem.alloc(Target, self.blocks.len);
        defer mem.free(positions);
        const ends = try mem.alloc(usize, self.blocks.len);
        defer mem.free(ends);

        for (self.blocks) |*b| {
            positions[b.id] = @intCast(out.currentPosition());
            try out.emitBlock(mem, b, intervals);
            ends[b.id] = out.currentPosition();
        }

        out.patchTargets(positions);

        var catches: std.ArrayList(CatchEntry) = .empty;
        for (self.blocks) |*b| {
            const pad_id = b.catch_handler orelse continue;
            const start = positions[b.id];
            const end = ends[b.id];
            if (start == end) continue;

            const handler_pc = std.math.cast(u20, positions[pad_id]) orelse
                return error.TargetOutOfRange;
            if (catches.items.len > 0) {
                const last = &catches.items[catches.items.len - 1];
                if (last.end_pc == start and last.handler_pc == handler_pc) {
                    last.end_pc = std.math.cast(u20, end) orelse return error.TargetOutOfRange;
                    continue;
                }
            }
            try catches.append(arena, .{
                .start_pc = std.math.cast(u20, start) orelse return error.TargetOutOfRange,
                .end_pc = std.math.cast(u20, end) orelse return error.TargetOutOfRange,
                .handler_pc = handler_pc,
                .kind = if (self.blocks[pad_id].is_ensure_pad) .ensure else .rescue,
            });
        }

        try compactJumps(arena, &out, &catches);

        std.debug.assert(out.origins.items.len == out.insns.items.len);

        const insns = try out.insns.toOwnedSlice(mem);
        errdefer mem.free(insns);
        const origins = try out.origins.toOwnedSlice(mem);
        errdefer mem.free(origins);
        try verify(insns);
        if (check) try checkAllocation(mem, self, func.arity.argc(), frame, insns, out.symbols.items, catches.items);
        return .{ .insns = insns, .catches = catches.items, .origins = origins };
    }
};

const VStub = struct {
    from: u32,
    to: u32,
    id: u32,
    copies: []const parcopy.RegisterCopy(Location),
};

const VLirLower = struct {
    mem: std.mem.Allocator,
    arena: std.mem.Allocator,
    func: *Function,
    sealed: bool,
    fusion: *const Fusion,
    vregs: []?Location,
    blocks: *std.ArrayList(LirBlock),
    stubs: []const VStub = &.{},
    vreg_count: u32 = 0,

    fn newVReg(self: *VLirLower) Location {
        const id = self.vreg_count;
        self.vreg_count += 1;
        return .{ .vreg = id };
    }

    fn vregOf(self: *VLirLower, insn: *Insn) Location {
        const target = insn.resolve();
        if (self.vregs[target.id]) |loc| return loc;
        const loc = self.newVReg();
        self.vregs[target.id] = loc;
        return loc;
    }

    fn isUsed(self: *const VLirLower, insn: *Insn) bool {
        const id = insn.resolve().id;
        return id < self.fusion.uses.len and self.fusion.uses[id] != 0;
    }

    fn emit(self: *VLirLower, block_idx: usize, origin: OriginId, insn: VLirInsn) !void {
        const b = &self.blocks.items[block_idx];
        try b.insns.append(self.mem, insn);
        try b.origins.append(self.mem, origin);
    }

    fn childIndexOf(self: *const VLirLower, f: *Function) !u16 {
        const i = std.mem.indexOfScalar(*Function, self.func.children, f) orelse
            return error.ChildNotFound;
        if (i > std.math.maxInt(u16)) return error.TooManyChildren;
        return @intCast(i);
    }

    fn stubOrBlock(self: *const VLirLower, from: u64, to: u64) Target {
        for (self.stubs) |stub| {
            if (stub.from == from and stub.to == to) return stub.id;
        }
        return @intCast(to);
    }

    fn edgeCopies(self: *VLirLower, succ: *BasicBlock, pred_index: usize) ![]parcopy.RegisterCopy(Location) {
        var list: std.ArrayList(parcopy.RegisterCopy(Location)) = .empty;
        var phis = succ.phiIter();
        while (phis.next()) |phi| {
            if (phi.alias != null) continue;
            if (!self.isUsed(phi)) continue;
            const src = self.vregOf(phi.data.phi.params.items[pred_index]);
            const dst = self.vregOf(phi);
            if (!src.eql(dst)) try list.append(self.arena, .{ .source = src, .destination = dst });
        }
        return list.toOwnedSlice(self.arena);
    }

    fn emitParallel(self: *VLirLower, block_idx: usize, origin: OriginId, moves: []const parcopy.RegisterCopy(Location)) !void {
        if (moves.len == 0) return;
        const spare: Location = .{ .vreg = self.vreg_count };
        var used_spare = false;
        const seq = try parcopy.sequentializeRegister(Location, self.arena, moves, spare);
        for (seq) |c| {
            if (c.source.eql(spare) or c.destination.eql(spare)) used_spare = true;
            try self.emit(block_idx, origin, .{ .mov = .{ .dst = c.destination, .src = c.source } });
        }
        if (used_spare) self.vreg_count += 1;
    }

    fn lowerInsn(
        self: *VLirLower,
        block_idx: usize,
        insn: *Insn,
        b: *BasicBlock,
        tail: []const ?[]parcopy.RegisterCopy(Location),
    ) !void {
        const origin = insn.origin;
        switch (insn.data) {
            .phi => {},
            .getparam => |x| {
                if (!self.isUsed(insn)) return;
                const dst = self.vregOf(insn);
                if (x.index < max_args) {
                    try self.emit(block_idx, origin, .{ .mov = .{
                        .dst = dst,
                        .src = Location.fromReg(arg(@intCast(x.index))),
                    } });
                } else {
                    const back: u16 = @intCast(@as(usize, self.func.arity.argc()) - x.index + 1);
                    try self.emit(block_idx, origin, .{ .ldrarg = .{ .dst = dst, .back = back } });
                }
            },

            .alen => |x| try self.emit(block_idx, origin, .{ .alen = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.ary) } }),
            .ldrealcls => |x| try self.emit(block_idx, origin, .{ .ldrealcls = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.in) } }),
            .alias => |x| try self.emit(block_idx, origin, .{ .alias = .{
                .cref = self.vregOf(x.cref),
                .new_name = self.vregOf(x.new_name),
                .old_name = self.vregOf(x.old_name),
                .lock = x.lock,
            } }),
            .aset => |x| try self.emit(block_idx, origin, .{ .aset = .{
                .recv = self.vregOf(x.recv),
                .key = self.vregOf(x.key),
                .value = self.vregOf(x.value),
            } }),
            .aget => |x| try self.emit(block_idx, origin, .{ .aget = .{
                .dst = self.vregOf(insn),
                .recv = self.vregOf(x.recv),
                .key = self.vregOf(x.key),
            } }),
            .ashl => |x| try self.emit(block_idx, origin, .{ .ashl = .{
                .recv = self.vregOf(x.recv),
                .value = self.vregOf(x.value),
            } }),
            .hset => |x| try self.emit(block_idx, origin, .{ .hset = .{
                .recv = self.vregOf(x.recv),
                .key = self.vregOf(x.key),
                .value = self.vregOf(x.value),
            } }),
            .hget => |x| {
                try self.emit(block_idx, origin, .{ .hget = .{
                    .recv = self.vregOf(x.recv),
                    .key = self.vregOf(x.key),
                } });
                if (self.isUsed(insn)) {
                    try self.emit(block_idx, origin, .{ .mov = .{ .dst = self.vregOf(insn), .src = Location.fromReg(ret) } });
                }
            },
            .cget => |x| {
                const recv = self.vregOf(x.recv);
                const dst = self.vregOf(insn);
                if (immediate(u8, x.key)) |imm| {
                    try self.emit(block_idx, origin, .{ .cgeti = .{ .dst = dst, .recv = recv, .imm = imm } });
                } else {
                    try self.emit(block_idx, origin, .{ .cget = .{ .dst = dst, .recv = recv, .key = self.vregOf(x.key) } });
                }
            },
            .isa => |x| try self.emit(block_idx, origin, .{ .isa = .{
                .dst = self.vregOf(insn),
                .recv = self.vregOf(x.recv),
                .mod = self.vregOf(x.mod),
                .kind_of = x.kind_of,
            } }),
            .cset => |x| try self.emit(block_idx, origin, .{ .cset = .{
                .recv = self.vregOf(x.recv),
                .key = self.vregOf(x.key),
                .value = self.vregOf(x.value),
            } }),
            .loadi => |x| if (!self.fusion.absorbed(insn)) try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = .{ .imm = try fixnum(x.val) },
            } }),
            .loadfloat => |x| try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = floatImmediate(x.val),
            } }),
            .loadnil => try self.emit(block_idx, origin, .{ .ldrimm = .{ .dst = self.vregOf(insn), .val = .{ .imm = .qnil } } }),
            .loadcref => try self.emit(block_idx, origin, .{ .ldrcref = .{ .dst = self.vregOf(insn) } }),
            .loadself => try self.emit(block_idx, origin, .{ .ldrself = .{ .dst = self.vregOf(insn) } }),
            .loadfrozencore => try self.emit(block_idx, origin, .{ .ldrfrozencore = .{ .dst = self.vregOf(insn) } }),
            .loadrootcbase => try self.emit(block_idx, origin, .{ .ldrrootcbase = .{ .dst = self.vregOf(insn) } }),
            .loadblock => |x| try self.emit(block_idx, origin, .{ .ldrblock = .{
                .dst = self.vregOf(insn),
                .maybe_bmethod = x.maybe_bmethod,
            } }),
            .block_given => {
                const tmp = self.newVReg();
                try self.emit(block_idx, origin, .{ .ldrblock = .{ .dst = tmp, .maybe_bmethod = true } });
                try self.emit(block_idx, origin, .{ .tst = .{ .dst = self.vregOf(insn), .src = tmp } });
            },
            .new_hash => |x| try self.emit(block_idx, origin, .{ .newhash = .{ .dst = self.vregOf(insn), .size = self.vregOf(x.size) } }),
            .new_array => |x| try self.emit(block_idx, origin, .{ .newarray = .{ .dst = self.vregOf(insn), .size = self.vregOf(x.size) } }),
            .newrange => |x| try self.emit(block_idx, origin, .{ .newrange = .{
                .dst = self.vregOf(insn),
                .begin = self.vregOf(x.begin),
                .end = self.vregOf(x.end),
                .exclude = x.exclude,
            } }),
            .getexception => try self.emit(block_idx, origin, .{ .ldrexc = .{ .dst = self.vregOf(insn) } }),
            .setexception => |x| try self.emit(block_idx, origin, .{ .strexc = .{ .src = self.vregOf(x.in) } }),
            .loadtrue => try self.emit(block_idx, origin, .{ .ldrimm = .{ .dst = self.vregOf(insn), .val = .{ .imm = .qtrue } } }),
            .loadfalse => try self.emit(block_idx, origin, .{ .ldrimm = .{ .dst = self.vregOf(insn), .val = .{ .imm = .qfalse } } }),
            .loadbig => |x| try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = .{ .big = .{ .digits = x.digits, .negative = x.negative } },
            } }),
            .loadstr => |x| try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = .{ .str = .{ .bytes = x.val, .enc = x.enc } },
            } }),
            .dup => |x| try self.emit(block_idx, origin, .{ .dup = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.in),
                .layout = x.layout,
            } }),
            .loadencoding => |x| try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = .{ .encoding = x.enc },
            } }),
            .loadregexp => |x| try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = .{ .regexp = .{ .bytes = x.val, .enc = x.enc, .options = x.options } },
            } }),
            .loadarray => |x| try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = .{ .array = x.elems },
            } }),
            .loadrange => |x| try self.emit(block_idx, origin, .{ .ldrimm = .{
                .dst = self.vregOf(insn),
                .val = .{ .range = x },
            } }),
            .toregexp => |x| try self.emit(block_idx, origin, .{ .toregexp = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.val),
                .options = x.options,
                .enc = x.enc,
            } }),
            .anytostring => |x| try self.emit(block_idx, origin, .{ .anytostring = .{
                .dst = self.vregOf(insn),
                .recv = self.vregOf(x.recv),
                .str = self.vregOf(x.str),
            } }),
            .concatstring => |x| try self.emit(block_idx, origin, .{ .concatstring = .{
                .dst = self.vregOf(insn),
                .lhs = self.vregOf(x.lhs),
                .rhs = self.vregOf(x.rhs),
                .ascii_enc = x.ascii_enc,
            } }),
            inline .gte, .gt, .lte, .lt => |x, tag| if (!self.fusion.fusesBranch(insn)) try self.emit(block_idx, origin, @unionInit(VLirInsn, @tagName(tag), .{
                .dst = self.vregOf(insn),
                .lhs = self.vregOf(x.lhs),
                .rhs = self.vregOf(x.rhs),
            })),
            .not => |x| try self.emit(block_idx, origin, .{ .not = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.in) } }),
            .intern => |x| try self.emit(block_idx, origin, .{ .intern = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.recv) } }),
            .allocate => |x| try self.emit(block_idx, origin, .{ .allocate = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.class) } }),
            .loadsym => |x| try self.emit(block_idx, origin, .{ .ldrsym = .{ .dst = self.vregOf(insn), .name = x.name } }),
            .get_constant => |x| try self.emit(block_idx, origin, .{ .ldrconst = .{
                .dst = self.vregOf(insn),
                .owner = self.vregOf(x.owner),
                .name = x.name,
            } }),
            .defined => |x| try self.emit(block_idx, origin, .{ .defined = .{
                .dst = self.vregOf(insn),
                .on = self.vregOf(x.on),
                .caller = self.vregOf(x.caller),
                .what = x.what,
                .kind = x.kind,
            } }),
            .set_constant => |x| try self.emit(block_idx, origin, .{ .strconst = .{
                .owner = self.vregOf(x.owner),
                .name = x.name,
                .src = self.vregOf(x.value),
            } }),
            .get_cbase => |x| try self.emit(block_idx, origin, .{ .ldrcbase = .{ .dst = self.vregOf(insn), .cref = self.vregOf(x.cref) } }),
            .get_global => |x| if (@import("../../ractor.zig").isLocalGlobalNamed(x.name))
                try self.emit(block_idx, origin, .{ .ldrrglobal = .{ .dst = self.vregOf(insn), .name = x.name } })
            else
                try self.emit(block_idx, origin, .{ .ldrglobal = .{ .dst = self.vregOf(insn), .name = x.name } }),
            .set_global => |x| try self.emit(block_idx, origin, .{ .strglobal = .{ .src = self.vregOf(x.value), .name = x.name } }),
            .setiv => |x| try self.emit(block_idx, origin, .{ .strivar = .{
                .recv = self.vregOf(x.recv),
                .name = x.name,
                .src = self.vregOf(x.value),
            } }),
            .setselfiv => |x| try self.emit(block_idx, origin, .{ .strselfivar = .{ .name = x.name, .src = self.vregOf(x.value) } }),
            .setclassiv => |x| try self.emit(block_idx, origin, .{ .strclsivar = .{
                .recv = self.vregOf(x.recv),
                .name = x.name,
                .src = self.vregOf(x.value),
            } }),
            .getiv => |x| try self.emit(block_idx, origin, .{ .ldrivar = .{
                .dst = self.vregOf(insn),
                .recv = self.vregOf(x.recv),
                .name = x.name,
            } }),
            .getselfiv => |x| try self.emit(block_idx, origin, .{ .ldrselfivar = .{ .dst = self.vregOf(insn), .name = x.name } }),
            .getclassiv => |x| try self.emit(block_idx, origin, .{ .ldrclsivar = .{
                .dst = self.vregOf(insn),
                .recv = self.vregOf(x.recv),
                .name = x.name,
            } }),
            .bindtype => |x| try self.emit(block_idx, origin, .{ .bindtype = .{
                .obj = self.vregOf(x.obj),
                .class = if (x.class) |k| self.vregOf(k) else null,
                .atoms = x.atoms,
                .index = x.index,
                .count = x.count,
            } }),
            .isbuiltin => |x| try self.emit(block_idx, origin, .{ .isbuiltin = .{
                .dst = self.vregOf(insn),
                .recv = self.vregOf(x.recv),
                .name = x.name,
                .owner = x.owner,
            } }),
            .tst => |x| try self.emit(block_idx, origin, .{ .tst = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.in) } }),
            .eql => |x| try self.emit(block_idx, origin, .{ .eql = .{
                .dst = self.vregOf(insn),
                .lhs = self.vregOf(x.lhs),
                .rhs = self.vregOf(x.rhs),
            } }),
            .istype => |x| try self.emit(block_idx, origin, .{ .istype = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.in),
                .class = if (x.class) |k| self.vregOf(k) else null,
                .types = x.types,
            } }),
            .guardtype, .demote => unreachable,
            .checktype => |x| try self.emit(block_idx, origin, .{ .checktype = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.in),
                .types = x.types,
            } }),
            .checkcmp => |x| try self.emit(block_idx, origin, .{ .checkcmp = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.in),
                .lhs = self.vregOf(x.lhs),
                .rhs = self.vregOf(x.rhs),
            } }),
            .checkenc => |x| try self.emit(block_idx, origin, .{ .checkenc = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.in),
                .other = self.vregOf(x.other),
            } }),
            .checkdecl => |x| try self.emit(block_idx, origin, .{ .checkdecl = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.in),
                .class = if (x.class) |k| self.vregOf(k) else null,
                .bound_type = if (x.bound_type) |t| self.vregOf(t) else null,
                .types = x.types,
            } }),
            .getboundtype => |x| try self.emit(block_idx, origin, .{ .ldrboundtype = .{
                .dst = self.vregOf(insn),
                .recv = self.vregOf(x.recv),
                .index = x.index,
            } }),
            .getselfboundtype => |x| try self.emit(block_idx, origin, .{ .ldrselfboundtype = .{
                .dst = self.vregOf(insn),
                .index = x.index,
            } }),
            .fixsign => |x| try self.emit(block_idx, origin, .{ .fixsign = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.in) } }),
            inline .add, .sub => |x, tag| if (immediate(i16, x.rhs)) |imm| try self.emit(block_idx, origin, @unionInit(VLirInsn, @tagName(tag) ++ "i", .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.lhs),
                .imm = imm,
            })) else try self.emit(block_idx, origin, @unionInit(VLirInsn, @tagName(tag), .{
                .dst = self.vregOf(insn),
                .lhs = self.vregOf(x.lhs),
                .rhs = self.vregOf(x.rhs),
            })),
            inline .mul, .div, .mod, .bitand, .bitor, .bitxor, .shl, .shr => |x, tag| try self.emit(block_idx, origin, @unionInit(VLirInsn, @tagName(tag), .{
                .dst = self.vregOf(insn),
                .lhs = self.vregOf(x.lhs),
                .rhs = self.vregOf(x.rhs),
            })),
            .saturating_add => |x| try self.emit(block_idx, origin, .{ .satadd = .{
                .dst = self.vregOf(insn),
                .src = self.vregOf(x.src),
                .imm = x.imm,
            } }),
            .define_method => |x| try self.emit(block_idx, origin, .{ .defmethod = .{
                .name = x.name,
                .child = try self.childIndexOf(x.func),
            } }),
            .definesmethod => |x| try self.emit(block_idx, origin, .{ .defsmethod = .{
                .recv = self.vregOf(x.recv),
                .cref = self.vregOf(x.cref),
                .name = x.name,
                .child = try self.childIndexOf(x.func),
            } }),
            .define_class => |x| {
                try self.emit(block_idx, origin, .{ .defclass = .{
                    .cbase = self.vregOf(x.cbase),
                    .cref = self.vregOf(x.cref),
                    .super = self.vregOf(x.superclass),
                    .name = x.name,
                    .child = try self.childIndexOf(x.func),
                } });
                if (self.isUsed(insn)) {
                    try self.emit(block_idx, origin, .{ .mov = .{ .dst = self.vregOf(insn), .src = Location.fromReg(ret) } });
                }
            },
            .define_sclass => |x| {
                try self.emit(block_idx, origin, .{ .defsclass = .{
                    .recv = self.vregOf(x.recv),
                    .cref = self.vregOf(x.cref),
                    .child = try self.childIndexOf(x.func),
                } });
                if (self.isUsed(insn)) {
                    try self.emit(block_idx, origin, .{ .mov = .{ .dst = self.vregOf(insn), .src = Location.fromReg(ret) } });
                }
            },
            .define_module => |x| {
                try self.emit(block_idx, origin, .{ .defmodule = .{
                    .cbase = self.vregOf(x.cbase),
                    .cref = self.vregOf(x.cref),
                    .name = x.name,
                    .child = try self.childIndexOf(x.func),
                } });
                if (self.isUsed(insn)) {
                    try self.emit(block_idx, origin, .{ .mov = .{ .dst = self.vregOf(insn), .src = Location.fromReg(ret) } });
                }
            },
            .makeblock => |x| try self.emit(block_idx, origin, .{ .makeblock = .{
                .dst = self.vregOf(insn),
                .self = self.vregOf(x.self),
                .cref = self.vregOf(x.cref),
                .ep = self.vregOf(x.ep),
                .child = try self.childIndexOf(x.func),
            } }),
            .escape_env => |x| try self.emit(block_idx, origin, .{ .escape_env = .{ .dst = self.vregOf(insn), .cur = self.vregOf(x.cur) } }),
            .escape_block => |x| try self.emit(block_idx, origin, .{ .escape_block = .{ .dst = self.vregOf(insn), .cur = self.vregOf(x.block) } }),
            .checkblock => |x| try self.emit(block_idx, origin, .{ .checkblock = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.block) } }),
            .blockself => |x| try self.emit(block_idx, origin, .{ .ldrblockself = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.block) } }),
            .invokeblock => |x| try self.lowerInvokeBlock(block_idx, origin, insn, x),
            .invokebuiltin => |x| try self.lowerInvokeBuiltin(block_idx, origin, insn, x),
            .call => |x| {
                if (if (self.sealed) callBinOpKind(x) else null) |kind| {
                    const lhs = self.vregOf(x.recv);
                    const dst = self.vregOf(insn);
                    if (immediate(u8, x.params[0])) |imm| {
                        try self.emit(block_idx, origin, .{ .binopi = .{ .dst = dst, .lhs = lhs, .imm = imm, .kind = kind } });
                    } else {
                        try self.emit(block_idx, origin, .{ .binop = .{ .dst = dst, .lhs = lhs, .rhs = self.vregOf(x.params[0]), .kind = kind } });
                    }
                } else {
                    try self.lowerCall(block_idx, origin, insn, x);
                }
            },
            .callself => |x| try self.lowerCall(block_idx, origin, insn, x),
            .param_layout => try self.emit(block_idx, origin, .{ .ldrlayout = .{ .dst = self.vregOf(insn) } }),
            .param_given => |x| try self.emit(block_idx, origin, .{ .paramgiven = .{ .dst = self.vregOf(insn), .src = self.vregOf(x.raw) } }),
            .gather_rest => |x| {
                for (x.slots, 0..) |slot, j| {
                    try self.emit(block_idx, origin, .{ .mov = .{
                        .dst = Location.fromReg(arg(@intCast(x.first + j))),
                        .src = self.vregOf(slot),
                    } });
                }
                try self.emit(block_idx, origin, .{ .gather_rest = .{
                    .dst = self.vregOf(insn),
                    .first = x.first,
                    .layout = self.vregOf(x.layout),
                } });
            },

            .get_ep => |x| try self.emit(block_idx, origin, .{ .ldrep = .{ .dst = self.vregOf(insn), .depth = x.depth } }),
            .getlocal => |x| try self.emit(block_idx, origin, .{ .ldrlocal = .{
                .dst = self.vregOf(insn),
                .ep = self.vregOf(x.ep),
                .offset = x.offset,
            } }),
            .setlocal => |x| try self.emit(block_idx, origin, .{ .strlocal = .{
                .ep = self.vregOf(x.ep),
                .offset = x.offset,
                .src = self.vregOf(x.value),
            } }),

            .leave => |x| try self.emit(block_idx, origin, .{ .leave = .{ .src = self.vregOf(x.in) } }),
            .throw => |x| try self.emit(block_idx, origin, .{ .throw = .{ .src = self.vregOf(x.in), .kind = x.kind } }),
            .jump => |x| {
                if (tail[b.name]) |copies| try self.emitParallel(block_idx, origin, copies);
                try self.emit(block_idx, origin, .{ .jump = .{ .target = self.stubOrBlock(b.name, x.target.name) } });
            },
            .cond => |x| if (self.fusion.fusesBranch(x.condition.resolve())) {
                const cmp = x.condition.resolve();
                const kind: CmpKind, const lhs: *Insn, const rhs: *Insn = switch (cmp.data) {
                    inline .lt, .lte, .gt, .gte => |c, tag| .{ @field(CmpKind, @tagName(tag)), c.lhs, c.rhs },
                    else => unreachable,
                };
                const truthy = self.stubOrBlock(b.name, x.truthy.name);
                const falsy = self.stubOrBlock(b.name, x.falsy.name);
                const l = self.vregOf(lhs);
                try self.emit(block_idx, cmp.origin, if (immediate(i8, rhs)) |imm|
                    .{ .brcmpi = .{ .kind = kind, .lhs = l, .imm = imm, .truthy = truthy, .falsy = falsy } }
                else
                    .{ .brcmp = .{ .kind = kind, .lhs = l, .rhs = self.vregOf(rhs), .truthy = truthy, .falsy = falsy } });
            } else try self.emit(block_idx, origin, .{ .brif = .{
                .cond = self.vregOf(x.condition),
                .truthy = self.stubOrBlock(b.name, x.truthy.name),
                .falsy = self.stubOrBlock(b.name, x.falsy.name),
            } }),
        }
    }

    fn lowerInvokeBuiltin(
        self: *VLirLower,
        block_idx: usize,
        origin: OriginId,
        insn: *Insn,
        ib: @FieldType(ir.Instruction, "invokebuiltin"),
    ) !void {
        const argc = ib.params.len;
        if (argc > max_args) return error.TooManyArguments;
        for (ib.params, 0..) |param, i| {
            try self.emit(block_idx, origin, .{ .mov = .{
                .dst = Location.fromReg(arg(@intCast(i))),
                .src = self.vregOf(param),
            } });
        }
        try self.emit(block_idx, origin, .{ .invokebuiltin = .{
            .index = ib.index,
            .argc = @intCast(argc),
        } });
        if (self.isUsed(insn)) {
            try self.emit(block_idx, origin, .{ .mov = .{ .dst = self.vregOf(insn), .src = Location.fromReg(ret) } });
        }
    }

    fn lowerInvokeBlock(
        self: *VLirLower,
        block_idx: usize,
        origin: OriginId,
        insn: *Insn,
        ib: @FieldType(ir.Instruction, "invokeblock"),
    ) !void {
        const argc = ib.params.len + 1;
        if (argc > max_args) return error.TooManyArguments;
        try self.emit(block_idx, origin, .{ .mov = .{ .dst = Location.fromReg(arg(0)), .src = self.vregOf(ib.self) } });
        for (ib.params, 0..) |param, i| {
            try self.emit(block_idx, origin, .{ .mov = .{
                .dst = Location.fromReg(arg(@intCast(i + 1))),
                .src = self.vregOf(param),
            } });
        }
        try self.emit(block_idx, origin, .{ .mov = .{ .dst = Location.fromReg(blk_transfer), .src = self.vregOf(ib.block) } });
        try self.emit(block_idx, origin, .{ .invokeblock = .{
            .argc = @intCast(argc),
            .pair = ib.pair,
            .splat = ib.splat,
            .kwsplat = ib.kwsplat,
        } });
        if (self.isUsed(insn)) {
            try self.emit(block_idx, origin, .{ .mov = .{ .dst = self.vregOf(insn), .src = Location.fromReg(ret) } });
        }
    }

    fn lowerCall(
        self: *VLirLower,
        block_idx: usize,
        origin: OriginId,
        insn: *Insn,
        call: anytype,
    ) !void {
        const recv_self = !@hasField(@TypeOf(call), "recv");
        const argc = call.params.len + 1;
        const reg_params = @min(call.params.len, max_args - 1);
        const overflow = call.params.len - reg_params;
        if (call.flags.has_splat and overflow > 0) return error.TooManyArguments;

        for (call.params[reg_params..]) |param| {
            try self.emit(block_idx, origin, .{ .pusharg = .{ .src = self.vregOf(param) } });
        }
        if (overflow > 0) try self.emit(block_idx, origin, .{ .pushcount = .{ .count = @intCast(overflow) } });

        if (!recv_self) {
            try self.emit(block_idx, origin, .{ .mov = .{ .dst = Location.fromReg(arg(0)), .src = self.vregOf(call.recv) } });
        }
        for (call.params[0..reg_params], 0..) |param, i| {
            try self.emit(block_idx, origin, .{ .mov = .{
                .dst = Location.fromReg(arg(@intCast(i + 1))),
                .src = self.vregOf(param),
            } });
        }
        if (call.block) |blk| {
            try self.emit(block_idx, origin, .{ .mov = .{ .dst = Location.fromReg(blk_transfer), .src = self.vregOf(blk) } });
        }

        try self.emit(block_idx, origin, .{ .call = .{
            .name = call.name,
            .argc = @intCast(argc),
            .has_block = call.block != null,
            .self_call = call.flags.self_call,
            .super = call.flags.super,
            .has_splat = call.flags.has_splat,
            .has_forward = call.flags.has_forward,
            .has_kwsplat = call.flags.has_kwsplat,
            .dispatch = call.flags.dispatch,
            .vcall = call.flags.vcall,
            .kw_names = call.flags.kw_names,
            .static = call.flags.static,
            .final = call.flags.final,
            .simple = call.flags.simple,
            .recv_self = recv_self,
        } });

        if (overflow > 0) try self.emit(block_idx, origin, .{ .dropargs = .{ .count = @intCast(overflow) } });
        if (call.flags.has_splat) try self.emit(block_idx, origin, .{ .dropargs = .{ .count = 0, .dynamic = true } });

        if (self.isUsed(insn)) {
            try self.emit(block_idx, origin, .{ .mov = .{ .dst = self.vregOf(insn), .src = Location.fromReg(ret) } });
        }
    }
};

pub fn compile(mem: std.mem.Allocator, func: *Function) !Compiled {
    return compileWithRegs(mem, func, num_regs);
}

pub fn compileWithRegs(mem: std.mem.Allocator, func: *Function, regs: usize) !Compiled {
    std.debug.assert(regs > 0 and regs <= num_regs);

    try func.dropGuards();
    try func.duplicateReturns();

    var scratch = std.heap.ArenaAllocator.init(mem);
    defer scratch.deinit();
    const a = scratch.allocator();

    const vlir = try VLirFunction.fromHir(a, func);
    const liveness = try vlir.analyze(a);
    const built = try vlir.buildIntervals(a, &liveness);
    const spills = try regalloc.linearScan(a, built.intervals, regs);
    try liveness.verifyHandlerLiveIn(built.intervals);
    const save_sets = try regalloc.computeSaves(a, built.intervals, built.call_sites);

    return vlir.rewrite(mem, func, built.intervals, spills, save_sets);
}

pub const Compiled = struct {
    insns: []LirInsn,
    catches: []const CatchEntry,

    origins: []OriginId,

    pub fn deinit(self: Compiled, mem: std.mem.Allocator) void {
        mem.free(self.insns);
        mem.free(self.origins);
    }
};

const BitMap = std.DynamicBitSetUnmanaged;

const BlockLiveness = struct {
    gen: BitMap,
    kill: BitMap,
    live_in: BitMap,

    fn deinit(self: *BlockLiveness, mem: std.mem.Allocator) void {
        self.gen.deinit(mem);
        self.kill.deinit(mem);
        self.live_in.deinit(mem);
    }
};

fn insnClobbers(insn: VLirInsn) regalloc.RegSet {
    if (insn.reenters()) return regalloc.all_regs;
    return switch (insn) {
        .invokebuiltin => |x| argWindow(x.argc),
        .gather_rest => |x| regRange(@intCast(x.first), @intCast(max_args - x.first)),
        else => 0,
    };
}

fn isDeadDef(intervals: []const Interval, vreg: u32, op_id: u64) bool {
    const ranges = intervals[vreg].ranges.items;
    if (ranges.len == 0) return true;
    return ranges.len == 1 and ranges[0].from == op_id and ranges[0].to == op_id + 1;
}

const Home = union(enum) {
    reg: Reg,
    slot: Slot,

    pub fn order(a: Home, b: Home) std.math.Order {
        const tags = std.math.order(@backingInt(a), @backingInt(b));
        if (tags != .eq) return tags;
        return switch (a) {
            .reg => |x| std.math.order(x, b.reg),
            .slot => |x| std.math.order(x, b.slot),
        };
    }
};

const Layout = struct {
    intervals: []Interval,
    env_base: Slot,

    fn homeOf(self: Layout, loc: Location) Home {
        return switch (loc) {
            .preg => |r| .{ .reg = r },
            .slot => |s| .{ .slot = s },
            .vreg => |v| blk: {
                const iv = self.intervals[v];
                if (iv.assigned) |r| break :blk .{ .reg = @intCast(r) };
                break :blk .{ .slot = self.env_base + @as(Slot, @intCast(iv.spill_slot.?)) };
            },
        };
    }
};

// Allocates scratch reload registers for spilled operands of one instruction.
const Site = struct {
    mem: std.mem.Allocator,
    out: *LirAssembler,

    held: [reload_regs.len]Slot = undefined,
    len: usize = 0,
    pending: ?Slot = null,

    fn read(self: *Site, loc: Location) !Reg {
        const home = self.out.layout.homeOf(loc);
        const slot = switch (home) {
            .reg => |r| return r,
            .slot => |s| s,
        };
        for (self.held[0..self.len], reload_regs[0..self.len]) |s, reg| {
            if (s == slot) return reg;
        }
        if (self.len == reload_regs.len) return error.OutOfReloadRegisters;
        const reg = reload_regs[self.len];
        self.held[self.len] = slot;
        self.len += 1;
        try self.out.appendReload(self.mem, .{ .ldrslot = .{ .dst = reg, .slot = slot } });
        return reg;
    }

    fn write(self: *Site, loc: Location) Reg {
        return switch (self.out.layout.homeOf(loc)) {
            .reg => |r| r,
            .slot => |s| blk: {
                self.pending = s;
                break :blk reload_a;
            },
        };
    }

    fn flush(self: *Site) !void {
        const slot = self.pending orelse return;
        try self.out.appendSpill(self.mem, .{ .strslot = .{ .slot = slot, .src = reload_a } });
    }
};

const check = std.debug.runtime_safety;

pub const RegOps = OperandList(Reg);

pub fn OperandList(comptime R: type) type {
    return struct {
        const Self = @This();
        pub const max_reads = max_args + 1;

        buf: [max_reads]R = undefined,
        len: u8 = 0,
        write: ?R = null,

        pub fn reads(self: *const Self) []const R {
            return self.buf[0..self.len];
        }

        fn read(self: *Self, reg: R) void {
            std.debug.assert(self.len < max_reads);
            self.buf[self.len] = reg;
            self.len += 1;
        }

        fn readArgs(self: *Self, from: u8, to: u8) void {
            for (from..to) |i| {
                const r = arg(@intCast(i));
                self.read(if (R == Reg) r else .{ .preg = r });
            }
        }

        fn writes(self: *Self, reg: R) void {
            self.write = reg;
        }
    };
}

const Operand = struct {
    reg: Reg,
    orig: ir.InstructionId,
};

const Op = struct {
    const max_reads = RegOps.max_reads;

    reads: [max_reads]Operand = undefined,
    read_len: u8 = 0,
    write: ?Operand = null,

    fn addReadId(self: *Op, reg: Reg, id: ir.InstructionId) void {
        std.debug.assert(self.read_len < max_reads);
        self.reads[self.read_len] = .{ .reg = reg, .orig = id };
        self.read_len += 1;
    }

    fn setWriteId(self: *Op, reg: Reg, id: ir.InstructionId) void {
        self.write = .{ .reg = reg, .orig = id };
    }

    fn readList(self: *const Op) []const Operand {
        return self.reads[0..self.read_len];
    }
};

const SymbolicIr = union(enum) {
    spill,
    reload,
    move,
    op: Op,
};

const LirAssembler = struct {
    insns: std.ArrayList(LirInsn) = .empty,
    symbols: std.ArrayList(SymbolicIr) = .empty,
    origins: std.ArrayList(OriginId) = .empty,
    cur_origin: OriginId = .none,

    layout: Layout,
    frame: Frame,
    arena: std.mem.Allocator,
    save_sets: regalloc.SaveSets,

    pub fn init(layout: Layout, frame: Frame, arena: std.mem.Allocator, save_sets: regalloc.SaveSets) LirAssembler {
        return .{ .layout = layout, .frame = frame, .arena = arena, .save_sets = save_sets };
    }

    pub fn deinit(self: *LirAssembler, mem: std.mem.Allocator) void {
        self.insns.deinit(mem);
        self.symbols.deinit(mem);
        self.origins.deinit(mem);
    }

    pub fn currentPosition(self: *LirAssembler) usize {
        return self.insns.items.len;
    }

    pub fn appendOp(self: *LirAssembler, mem: std.mem.Allocator, op: Op, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .{ .op = op });
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    pub fn appendReload(self: *LirAssembler, mem: std.mem.Allocator, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .reload);
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    pub fn appendMov(self: *LirAssembler, mem: std.mem.Allocator, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .move);
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    pub fn appendSpill(self: *LirAssembler, mem: std.mem.Allocator, insn: LirInsn) !void {
        if (check) try self.symbols.append(mem, .spill);
        try self.origins.append(mem, self.cur_origin);
        return try self.insns.append(mem, insn);
    }

    fn emitParallel(self: *LirAssembler, mem: std.mem.Allocator, moves: []const Move) !void {
        if (moves.len == 0) return;

        var parallel: std.ArrayList(HomeCopy) = .empty;
        defer parallel.deinit(self.arena);
        for (moves) |m| {
            try parallel.append(self.arena, .{ .source = m.src, .destination = m.dst });
        }

        const spare: Home = .{ .reg = parcopy_spare };
        for (try parcopy.sequentializeRegister(Home, self.arena, parallel.items, spare)) |c| {
            try self.emitMove(mem, c.source, c.destination);
        }
    }

    fn emitMove(self: *LirAssembler, mem: std.mem.Allocator, src: Home, dst: Home) !void {
        if (Home.order(src, dst) == .eq) return;
        switch (dst) {
            .reg => |d| switch (src) {
                .reg => |s| try self.appendMov(mem, .{ .mov = .{ .dst = d, .src = s } }),
                .slot => |s| try self.appendReload(mem, .{ .ldrslot = .{ .dst = d, .slot = s } }),
            },
            .slot => |d| switch (src) {
                .reg => |s| try self.appendSpill(mem, .{ .strslot = .{ .slot = d, .src = s } }),
                .slot => |s| {
                    try self.appendReload(mem, .{ .ldrslot = .{ .dst = reload_a, .slot = s } });
                    try self.appendSpill(mem, .{ .strslot = .{ .slot = d, .src = reload_a } });
                },
            },
        }
    }

    fn emitPushRun(self: *LirAssembler, mem: std.mem.Allocator, mask: regalloc.RegSet) !void {
        if (mask == 0) return;
        try self.appendSpill(mem, .{ .pushregs = .{ .mask = @intCast(mask) } });
    }

    fn emitPopRun(self: *LirAssembler, mem: std.mem.Allocator, mask: regalloc.RegSet) !void {
        if (mask == 0) return;
        try self.appendReload(mem, .{ .popregs = .{ .mask = @intCast(mask) } });
    }

    fn emitRetTail(self: *LirAssembler, mem: std.mem.Allocator, dst_vreg: ?u32, saved: regalloc.RegSet, fused: bool) !void {
        if (fused) {
            const v = dst_vreg orelse return;
            const src_reg: Reg = if (saved & (@as(regalloc.RegSet, 1) << ret) != 0) ret_scratch else ret;
            try self.emitMove(mem, .{ .reg = src_reg }, self.layout.homeOf(.{ .vreg = v }));
        } else {
            if (dst_vreg) |v| {
                try self.emitMove(mem, .{ .reg = ret }, self.layout.homeOf(.{ .vreg = v }));
            }
            try self.emitPopRun(mem, saved);
        }
    }

    fn emitCallBundle(self: *LirAssembler, mem: std.mem.Allocator, b: *const LirBlock, start_idx: usize) !usize {
        // Scan past leading `pusharg` / `pushcount` and `mov preg, vreg` arg staging.
        var idx = start_idx;
        const push_start = idx;
        while (idx < b.insns.items.len and (b.insns.items[idx] == .pusharg or b.insns.items[idx] == .pushcount)) : (idx += 1) {}
        const mov_start = idx;
        while (idx < b.insns.items.len and b.insns.items[idx] == .mov and b.insns.items[idx].mov.dst == .preg) : (idx += 1) {}

        const call_idx = idx;
        const call_insn = b.insns.items[call_idx];
        const call_pos = b.from + 2 + @as(u64, call_idx) * 2;
        const saved = self.save_sets.get(call_pos);
        self.cur_origin = b.origins.items[call_idx];

        try self.emitPushRun(mem, saved);

        // Emit overflow argument pushes before staging register arguments.
        const has_overflow = push_start < mov_start;
        for (push_start..mov_start) |pi| {
            self.cur_origin = b.origins.items[pi];
            switch (b.insns.items[pi]) {
                .pusharg => |p| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const r = try site.read(p.src);
                    var op: Op = .{};
                    if (p.src == .vreg) op.addReadId(r, p.src.vreg);
                    try self.appendOp(mem, op, .{ .pusharg = .{ .src = r } });
                },
                .pushcount => |pc| try self.appendOp(mem, .{}, .{ .pushcount = pc }),
                else => unreachable,
            }
        }

        self.cur_origin = b.origins.items[call_idx];
        var parallel: std.ArrayList(Move) = .empty;
        defer parallel.deinit(self.arena);
        var op: Op = .{};
        for (mov_start..call_idx) |mi| {
            const m = b.insns.items[mi].mov;
            const dst_reg = m.dst.preg;
            try appendMove(self.arena, &parallel, self.layout.homeOf(m.src), .{ .reg = dst_reg });
            if (m.src == .vreg) op.addReadId(dst_reg, m.src.vreg);
        }

        if (call_insn == .gather_rest) {
            const gr = call_insn.gather_rest;
            const clobbered = regRange(@intCast(gr.first), @intCast(max_args - gr.first));
            const layout_home = self.layout.homeOf(gr.layout);
            const layout_in_clobbered = layout_home == .reg and
                layout_home.reg < @bitSizeOf(regalloc.RegSet) and
                (clobbered & (@as(regalloc.RegSet, 1) << @intCast(layout_home.reg))) != 0;
            if (layout_in_clobbered) {
                try appendMove(self.arena, &parallel, layout_home, .{ .reg = reload_a });
            }
            try self.emitParallel(mem, parallel.items);

            var site: Site = .{ .mem = mem, .out = self };
            const layout_reg: Reg = if (layout_in_clobbered) reload_a else try site.read(gr.layout);
            if (gr.layout == .vreg) op.addReadId(layout_reg, gr.layout.vreg);

            const dst_reg = site.write(gr.dst);
            if (gr.dst == .vreg) op.setWriteId(dst_reg, gr.dst.vreg);
            try self.appendOp(mem, op, .{ .gather_rest = .{
                .dst = dst_reg,
                .first = gr.first,
                .layout = layout_reg,
            } });
            try site.flush();
            try self.emitPopRun(mem, saved);
            return call_idx + 1;
        }

        try self.emitParallel(mem, parallel.items);

        var next_idx = call_idx + 1;
        const drop_idx: ?usize = if (next_idx < b.insns.items.len and b.insns.items[next_idx] == .dropargs) blk: {
            const d = next_idx;
            next_idx += 1;
            break :blk d;
        } else null;

        const ret_vreg: ?u32 = if (next_idx < b.insns.items.len and
            b.insns.items[next_idx] == .mov and
            b.insns.items[next_idx].mov.dst == .vreg and
            b.insns.items[next_idx].mov.src.eql(Location.fromReg(ret)))
        blk: {
            const v = b.insns.items[next_idx].mov.dst.vreg;
            next_idx += 1;
            break :blk v;
        } else null;

        if (ret_vreg) |v| op.setWriteId(ret, v);

        const fused = switch (call_insn) {
            .call => |c| !has_overflow and !c.has_splat,
            .invokeblock, .invokebuiltin => true,
            else => unreachable,
        };

        switch (call_insn) {
            .call => |c| {
                var pc = c;
                pc.saved = if (fused) @intCast(saved) else 0;
                try self.appendOp(mem, op, .{ .call = pc });
            },
            .invokeblock => |ib| {
                var pib = ib;
                pib.saved = @intCast(saved);
                try self.appendOp(mem, op, .{ .invokeblock = pib });
            },
            .invokebuiltin => |ib| {
                var pib = ib;
                pib.saved = @intCast(saved);
                try self.appendOp(mem, op, .{ .invokebuiltin = pib });
            },
            else => unreachable,
        }

        if (drop_idx) |di| {
            try self.appendOp(mem, .{}, .{ .dropargs = b.insns.items[di].dropargs });
        }

        try self.emitRetTail(mem, ret_vreg, saved, fused);
        return next_idx;
    }

    fn emitGeneric(self: *LirAssembler, mem: std.mem.Allocator, insn: VLirInsn) !void {
        var site: Site = .{ .mem = mem, .out = self };
        var op: Op = .{};

        switch (insn) {
            .mov,
            .ldrarg,
            .pusharg,
            .pushcount,
            .dropargs,
            .pushregs,
            .popregs,
            .pushframe,
            .popframe,
            .call,
            .invokeblock,
            .invokebuiltin,
            .gather_rest,
            .hget,
            .cget,
            .cgeti,
            .isa,
            .cset,
            .binop,
            .binopi,
            .defclass,
            .defsclass,
            .defmodule,
            .defmethod,
            .defsmethod,
            .alias,
            .leave,
            .throw,
            => unreachable,

            inline else => |payload, tag| {
                const TargetPayload = @FieldType(LirInsn, @tagName(tag));
                var out_payload: TargetPayload = undefined;
                const info = @typeInfo(@TypeOf(payload)).@"struct";
                inline for (info.field_names, info.field_types) |name, F| {
                    const val = @field(payload, name);
                    if (F == Location) {
                        if (comptime std.mem.eql(u8, name, "dst")) {
                            const d = site.write(val);
                            @field(out_payload, name) = d;
                            if (val == .vreg) op.setWriteId(d, val.vreg);
                        } else {
                            const r = try site.read(val);
                            @field(out_payload, name) = r;
                            if (val == .vreg) op.addReadId(r, val.vreg);
                        }
                    } else if (F == ?Location) {
                        if (val) |loc| {
                            const r = try site.read(loc);
                            @field(out_payload, name) = r;
                            if (loc == .vreg) op.addReadId(r, loc.vreg);
                        } else {
                            @field(out_payload, name) = null;
                        }
                    } else {
                        @field(out_payload, name) = val;
                    }
                }
                try self.appendOp(mem, op, @unionInit(LirInsn, @tagName(tag), out_payload));
            },
        }
        try site.flush();
    }

    fn emitBlock(self: *LirAssembler, mem: std.mem.Allocator, b: *const LirBlock, intervals: []const Interval) !void {
        var i: usize = 0;

        if (b.entry) {
            self.cur_origin = if (b.origins.items.len > 0) b.origins.items[0] else .none;
            if (self.frame.slots != 0) try self.appendOp(mem, .{}, .{ .pushframe = self.frame });

            var entry_moves: std.ArrayList(Move) = .empty;
            defer entry_moves.deinit(self.arena);
            const OverflowLoad = struct { dst: Location, back: u16, origin: OriginId };
            var overflow_loads: std.ArrayList(OverflowLoad) = .empty;
            defer overflow_loads.deinit(self.arena);

            while (i < b.insns.items.len) : (i += 1) {
                switch (b.insns.items[i]) {
                    .mov => |m| {
                        if (m.dst == .vreg and m.src == .preg) {
                            try appendMove(self.arena, &entry_moves, .{ .reg = m.src.preg }, self.layout.homeOf(m.dst));
                        } else break;
                    },
                    .ldrarg => |x| {
                        if (x.dst == .vreg) {
                            try overflow_loads.append(self.arena, .{ .dst = x.dst, .back = x.back, .origin = b.origins.items[i] });
                        } else break;
                    },
                    else => break,
                }
            }

            try self.emitParallel(mem, entry_moves.items);
            for (overflow_loads.items) |ov| {
                self.cur_origin = ov.origin;
                switch (self.layout.homeOf(ov.dst)) {
                    .reg => |d| try self.appendReload(mem, .{ .ldrarg = .{ .dst = d, .back = ov.back } }),
                    .slot => |s| {
                        try self.appendReload(mem, .{ .ldrarg = .{ .dst = reload_a, .back = ov.back } });
                        try self.appendSpill(mem, .{ .strslot = .{ .slot = s, .src = reload_a } });
                    },
                }
            }
        }

        while (i < b.insns.items.len) {
            const insn = b.insns.items[i];
            const op_id = b.from + 2 + @as(u64, i) * 2;
            self.cur_origin = b.origins.items[i];

            switch (insn) {
                .pusharg, .pushcount, .call, .invokeblock, .invokebuiltin, .gather_rest => {
                    i = try self.emitCallBundle(mem, b, i);
                    continue;
                },
                .mov => |m| {
                    if (m.dst == .preg) {
                        i = try self.emitCallBundle(mem, b, i);
                        continue;
                    }
                    try self.emitMove(mem, self.layout.homeOf(m.src), self.layout.homeOf(m.dst));
                    i += 1;
                    continue;
                },
                .ldrarg => |x| {
                    switch (self.layout.homeOf(x.dst)) {
                        .reg => |d| try self.appendReload(mem, .{ .ldrarg = .{ .dst = d, .back = x.back } }),
                        .slot => |s| {
                            try self.appendReload(mem, .{ .ldrarg = .{ .dst = reload_a, .back = x.back } });
                            try self.appendSpill(mem, .{ .strslot = .{ .slot = s, .src = reload_a } });
                        },
                    }
                    i += 1;
                    continue;
                },
                .hget => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const recv = try site.read(x.recv);
                    const key = try site.read(x.key);
                    const saved = self.save_sets.get(op_id);
                    try self.emitPushRun(mem, saved);

                    var op: Op = .{};
                    if (x.recv == .vreg) op.addReadId(recv, x.recv.vreg);
                    if (x.key == .vreg) op.addReadId(key, x.key.vreg);

                    const next = i + 1;
                    const ret_vreg: ?u32 = if (next < b.insns.items.len and
                        b.insns.items[next] == .mov and
                        b.insns.items[next].mov.dst == .vreg and
                        b.insns.items[next].mov.src.eql(Location.fromReg(ret)))
                        b.insns.items[next].mov.dst.vreg
                    else
                        null;
                    if (ret_vreg) |v| op.setWriteId(ret, v);

                    try self.appendOp(mem, op, .{ .hget = .{ .recv = recv, .key = key, .saved = @intCast(saved) } });
                    try self.emitRetTail(mem, ret_vreg, saved, true);
                    i += if (ret_vreg != null) 2 else 1;
                    continue;
                },
                .cset => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const recv = try site.read(x.recv);
                    const key = try site.read(x.key);
                    const value = try site.read(x.value);
                    var op: Op = .{};
                    if (x.recv == .vreg) op.addReadId(recv, x.recv.vreg);
                    if (x.key == .vreg) op.addReadId(key, x.key.vreg);
                    if (x.value == .vreg) op.addReadId(value, x.value.vreg);
                    try self.appendOp(mem, op, .{ .cset = .{
                        .recv = recv,
                        .key = key,
                        .value = value,
                        .saved = @intCast(self.save_sets.get(op_id)),
                    } });
                    i += 1;
                    continue;
                },
                inline .cget, .cgeti, .isa, .binop, .binopi => |x, tag| {
                    var site: Site = .{ .mem = mem, .out = self };
                    var op: Op = .{};
                    const saved = self.save_sets.get(op_id);
                    const dead = x.dst == .vreg and isDeadDef(intervals, x.dst.vreg, op_id);
                    const dst_home = if (dead) null else self.layout.homeOf(x.dst);
                    const dst_reg: Reg = if (dst_home) |h| switch (h) {
                        .reg => |r| r,
                        .slot => if (saved & (@as(regalloc.RegSet, 1) << ret) != 0) ret_scratch else ret,
                    } else if (saved & (@as(regalloc.RegSet, 1) << ret) != 0) ret_scratch else ret;

                    const TargetPayload = @FieldType(LirInsn, @tagName(tag));
                    var out_payload: TargetPayload = undefined;
                    const info = @typeInfo(@TypeOf(x)).@"struct";
                    inline for (info.field_names, info.field_types) |name, F| {
                        const val = @field(x, name);
                        if (comptime std.mem.eql(u8, name, "dst")) {
                            @field(out_payload, name) = dst_reg;
                            if (!dead and val == .vreg) op.setWriteId(dst_reg, val.vreg);
                        } else if (comptime std.mem.eql(u8, name, "saved")) {
                            @field(out_payload, name) = @intCast(saved);
                        } else if (F == Location) {
                            const r = try site.read(val);
                            @field(out_payload, name) = r;
                            if (val == .vreg) op.addReadId(r, val.vreg);
                        } else {
                            @field(out_payload, name) = val;
                        }
                    }
                    try self.appendOp(mem, op, @unionInit(LirInsn, @tagName(tag), out_payload));
                    if (dst_home) |h| {
                        if (h == .slot) {
                            try self.appendSpill(mem, .{ .strslot = .{ .slot = h.slot, .src = dst_reg } });
                        }
                    }
                    i += 1;
                    continue;
                },
                .defclass => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const cbase = try site.read(x.cbase);
                    const cref = try site.read(x.cref);
                    const super = try site.read(x.super);
                    const saved = self.save_sets.get(op_id);
                    try self.emitPushRun(mem, saved);

                    var op: Op = .{};
                    if (x.cbase == .vreg) op.addReadId(cbase, x.cbase.vreg);
                    if (x.cref == .vreg) op.addReadId(cref, x.cref.vreg);
                    if (x.super == .vreg) op.addReadId(super, x.super.vreg);
                    const ret_vreg = nextRetMove(b, i + 1);
                    if (ret_vreg) |v| op.setWriteId(ret, v);

                    try self.appendOp(mem, op, .{ .defclass = .{
                        .cbase = cbase,
                        .cref = cref,
                        .super = super,
                        .name = x.name,
                        .child = x.child,
                    } });
                    try self.emitRetTail(mem, ret_vreg, saved, false);
                    i += if (ret_vreg != null) 2 else 1;
                    continue;
                },
                .defsclass => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const recv = try site.read(x.recv);
                    const cref = try site.read(x.cref);
                    const saved = self.save_sets.get(op_id);
                    try self.emitPushRun(mem, saved);

                    var op: Op = .{};
                    if (x.recv == .vreg) op.addReadId(recv, x.recv.vreg);
                    if (x.cref == .vreg) op.addReadId(cref, x.cref.vreg);
                    const ret_vreg = nextRetMove(b, i + 1);
                    if (ret_vreg) |v| op.setWriteId(ret, v);

                    try self.appendOp(mem, op, .{ .defsclass = .{
                        .recv = recv,
                        .cref = cref,
                        .child = x.child,
                    } });
                    try self.emitRetTail(mem, ret_vreg, saved, false);
                    i += if (ret_vreg != null) 2 else 1;
                    continue;
                },
                .defmodule => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const cbase = try site.read(x.cbase);
                    const cref = try site.read(x.cref);
                    const saved = self.save_sets.get(op_id);
                    try self.emitPushRun(mem, saved);

                    var op: Op = .{};
                    if (x.cbase == .vreg) op.addReadId(cbase, x.cbase.vreg);
                    if (x.cref == .vreg) op.addReadId(cref, x.cref.vreg);
                    const ret_vreg = nextRetMove(b, i + 1);
                    if (ret_vreg) |v| op.setWriteId(ret, v);

                    try self.appendOp(mem, op, .{ .defmodule = .{
                        .cbase = cbase,
                        .cref = cref,
                        .name = x.name,
                        .child = x.child,
                    } });
                    try self.emitRetTail(mem, ret_vreg, saved, false);
                    i += if (ret_vreg != null) 2 else 1;
                    continue;
                },
                .defmethod => |x| {
                    const saved = self.save_sets.get(op_id);
                    try self.emitPushRun(mem, saved);
                    try self.appendOp(mem, .{}, .{ .defmethod = x });
                    try self.emitPopRun(mem, saved);
                    i += 1;
                    continue;
                },
                .defsmethod => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const recv = try site.read(x.recv);
                    const cref = try site.read(x.cref);
                    const saved = self.save_sets.get(op_id);
                    try self.emitPushRun(mem, saved);
                    var op: Op = .{};
                    if (x.recv == .vreg) op.addReadId(recv, x.recv.vreg);
                    if (x.cref == .vreg) op.addReadId(cref, x.cref.vreg);
                    try self.appendOp(mem, op, .{ .defsmethod = .{
                        .recv = recv,
                        .cref = cref,
                        .name = x.name,
                        .child = x.child,
                    } });
                    try self.emitPopRun(mem, saved);
                    i += 1;
                    continue;
                },
                .alias => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const cref = try site.read(x.cref);
                    const new_name = try site.read(x.new_name);
                    const old_name = try site.read(x.old_name);
                    const saved = self.save_sets.get(op_id);
                    try self.emitPushRun(mem, saved);
                    var op: Op = .{};
                    if (x.cref == .vreg) op.addReadId(cref, x.cref.vreg);
                    if (x.new_name == .vreg) op.addReadId(new_name, x.new_name.vreg);
                    if (x.old_name == .vreg) op.addReadId(old_name, x.old_name.vreg);
                    try self.appendOp(mem, op, .{ .alias = .{
                        .cref = cref,
                        .new_name = new_name,
                        .old_name = old_name,
                        .lock = x.lock,
                    } });
                    try self.emitPopRun(mem, saved);
                    i += 1;
                    continue;
                },
                .leave => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const src = try site.read(x.src);
                    if (self.frame.slots != 0) try self.appendOp(mem, .{}, .{ .popframe = self.frame });
                    var op: Op = .{};
                    if (x.src == .vreg) op.addReadId(src, x.src.vreg);
                    try self.appendOp(mem, op, .{ .leave = .{ .src = src } });
                    i += 1;
                    continue;
                },
                .throw => |x| {
                    var site: Site = .{ .mem = mem, .out = self };
                    const src = try site.read(x.src);
                    if (self.frame.slots != 0) try self.appendOp(mem, .{}, .{ .popframe = self.frame });
                    var op: Op = .{};
                    if (x.src == .vreg) op.addReadId(src, x.src.vreg);
                    try self.appendOp(mem, op, .{ .throw = .{ .src = src, .kind = x.kind } });
                    i += 1;
                    continue;
                },
                else => {
                    try self.emitGeneric(mem, insn);
                    i += 1;
                },
            }
        }
    }

    fn nextRetMove(b: *const LirBlock, idx: usize) ?u32 {
        if (idx >= b.insns.items.len) return null;
        if (b.insns.items[idx] == .mov and
            b.insns.items[idx].mov.dst == .vreg and
            b.insns.items[idx].mov.src.eql(Location.fromReg(ret)))
        {
            return b.insns.items[idx].mov.dst.vreg;
        }
        return null;
    }

    fn patchTargets(self: *LirAssembler, positions: []const Target) void {
        for (self.insns.items) |*insn| {
            switch (insn.*) {
                .jump => |*x| x.target = positions[x.target],
                inline .brif, .brcmp, .brcmpi => |*x| {
                    x.truthy = positions[x.truthy];
                    x.falsy = positions[x.falsy];
                },
                else => {},
            }
        }
    }
};

fn followJump(insns: []const LirInsn, start: Target) Target {
    var pc = start;
    var hops: usize = 0;
    while (pc < insns.len and insns[pc] == .jump and hops < insns.len) : (hops += 1) {
        const next = insns[pc].jump.target;
        if (next == pc) break;
        pc = next;
    }
    return pc;
}

fn catchHandlerAt(catches: []const CatchEntry, pc: usize) ?u20 {
    for (catches) |c| {
        if (pc >= c.start_pc and pc < c.end_pc) return c.handler_pc;
    }
    return null;
}

/// Thread branch targets through `.jump` chains and drop fallthrough `.jump`s
/// that don't cross a catch-table boundary.
fn compactJumps(arena: std.mem.Allocator, out: *LirAssembler, catches: *std.ArrayList(CatchEntry)) !void {
    const insns = out.insns.items;
    const n = insns.len;
    if (n <= 1) return;

    for (insns) |*insn| {
        switch (insn.*) {
            .jump => |*x| x.target = followJump(insns, x.target),
            inline .brif, .brcmp, .brcmpi => |*x| {
                x.truthy = followJump(insns, x.truthy);
                x.falsy = followJump(insns, x.falsy);
            },
            else => {},
        }
    }

    const drop = try arena.alloc(bool, n);
    @memset(drop, false);
    var next_kept: usize = n;
    var i: usize = n;
    var any_dropped = false;
    while (i > 0) {
        i -= 1;
        if (insns[i] == .jump and next_kept < n) {
            const target = insns[i].jump.target;
            const redundant = target == next_kept or
                (insns[next_kept] == .jump and insns[next_kept].jump.target == target);
            if (redundant and catchHandlerAt(catches.items, i) == catchHandlerAt(catches.items, next_kept)) {
                drop[i] = true;
                any_dropped = true;
                continue;
            }
        }
        next_kept = i;
    }
    if (!any_dropped) return;

    const remap = try arena.alloc(Target, n + 1);
    var write: usize = 0;
    for (0..n) |pc| {
        remap[pc] = @intCast(write);
        if (drop[pc]) continue;
        if (write != pc) {
            insns[write] = insns[pc];
            out.origins.items[write] = out.origins.items[pc];
            if (check) out.symbols.items[write] = out.symbols.items[pc];
        }
        write += 1;
    }
    remap[n] = @intCast(write);
    out.insns.shrinkRetainingCapacity(write);
    out.origins.shrinkRetainingCapacity(write);
    if (check) out.symbols.shrinkRetainingCapacity(write);

    for (out.insns.items) |*insn| {
        switch (insn.*) {
            .jump => |*x| x.target = remap[x.target],
            inline .brif, .brcmp, .brcmpi => |*x| {
                x.truthy = remap[x.truthy];
                x.falsy = remap[x.falsy];
            },
            else => {},
        }
    }

    var cw: usize = 0;
    for (catches.items) |row| {
        const s: u20 = @intCast(remap[row.start_pc]);
        const e: u20 = @intCast(remap[row.end_pc]);
        if (s == e) continue;
        catches.items[cw] = .{
            .start_pc = s,
            .end_pc = e,
            .handler_pc = @intCast(remap[row.handler_pc]),
            .kind = row.kind,
        };
        cw += 1;
    }
    catches.shrinkRetainingCapacity(cw);
}

const Move = struct {
    src: Home,
    dst: Home,

    fn isIdentity(m: Move) bool {
        return Home.order(m.src, m.dst) == .eq;
    }
};

const HomeCopy = parcopy.RegisterCopy(Home);

// Ensure getparams are in the prologue
fn verifyParamPrologue(func: *Function) !void {
    for (func.blocks) |b| {
        var in_prologue = b.entry;
        var it = b.instructionIter(.{});
        while (it.next()) |insn| {
            if (insn.alias != null) continue;
            switch (insn.data) {
                .getparam => if (!in_prologue) return error.ParamsNotInEntryPrologue,
                .phi => {},
                else => in_prologue = false,
            }
        }
    }
}

fn appendMove(arena: std.mem.Allocator, list: *std.ArrayList(Move), src: Home, dst: Home) !void {
    const move: Move = .{ .src = src, .dst = dst };
    if (!move.isIdentity()) try list.append(arena, move);
}

fn expandMask(mask: regalloc.RegSet, buf: []Reg) []Reg {
    var m = mask;
    var i: usize = 0;
    while (m != 0) : (i += 1) {
        buf[i] = @intCast(@ctz(m));
        m &= m - 1;
    }
    return buf[0..i];
}

/// `T` is the immediate field of the insn that would absorb `op`.
fn immediate(comptime T: type, op: *Insn) ?T {
    const def = op.resolve();
    if (def.data != .loadi) return null;
    return std.math.cast(T, @as(i64, @bitCast(def.data.loadi.val)));
}

fn callBinOpKind(x: anytype) ?BinOpKind {
    if (x.params.len != 1 or x.block != null or x.flags.self_call or
        x.flags.super or x.flags.has_splat or x.flags.has_forward or
        x.flags.has_kwsplat or x.flags.kw_names.len != 0 or
        x.flags.final != null or
        x.flags.dispatch or x.flags.vcall) return null;
    const kind = BinOpKind.fromName(x.name) orelse return null;
    if (x.flags.static) |cls| {
        const is_float_op = switch (kind) {
            .add, .sub, .mul, .div, .lt, .le, .gt, .ge, .eq, .neq => true,
            else => false,
        };
        if (!std.mem.eql(u8, cls, "Integer") and
            !((kind == .shl or kind == .add) and std.mem.eql(u8, cls, "Array")) and
            !(is_float_op and std.mem.eql(u8, cls, "Float"))) return null;
    }
    return kind;
}

const Fusion = struct {
    uses: []u8 = &.{},
    imm_uses: []u8 = &.{},
    branches: std.DynamicBitSetUnmanaged = .{},

    fn plan(arena: std.mem.Allocator, blocks: []const *BasicBlock, insn_count: usize, sealed: bool) !Fusion {
        var out: Fusion = .{
            .uses = try arena.alloc(u8, insn_count),
            .imm_uses = try arena.alloc(u8, insn_count),
            .branches = try .initEmpty(arena, insn_count),
        };
        @memset(out.uses, 0);
        @memset(out.imm_uses, 0);
        for (blocks) |b| {
            var it = b.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                var ops = insn.data.inputIter();
                while (ops.next()) |op| out.uses[op.resolve().id] +|= 1;
            }
        }
        // The uses are all counted, so a branch can be decided at its `cond`.
        for (blocks) |b| {
            var prev: ?*Insn = null;
            var it = b.instructionIter(.{});
            while (it.next()) |insn| {
                if (insn.alias != null) continue;
                defer prev = insn;
                switch (insn.data) {
                    .add, .sub => |x| out.immediateUse(i16, x.rhs),
                    .cget => |x| out.immediateUse(u8, x.key),
                    .call => |x| if (sealed and callBinOpKind(x) != null) out.immediateUse(u8, x.params[0]),
                    .cond => |x| {
                        const p = prev orelse continue;
                        if (!p.isComparison() or x.condition.resolve() != p or out.uses[p.id] != 1) continue;
                        out.branches.set(p.id);
                        switch (p.data) {
                            inline .lt, .lte, .gt, .gte => |c| out.immediateUse(i8, c.rhs),
                            else => unreachable,
                        }
                    },
                    else => {},
                }
            }
        }
        return out;
    }

    fn immediateUse(self: *Fusion, comptime T: type, op: *Insn) void {
        if (immediate(T, op) != null) self.imm_uses[op.resolve().id] +|= 1;
    }

    fn fusesBranch(self: *const Fusion, insn: *const Insn) bool {
        return insn.id < self.branches.bit_length and self.branches.isSet(insn.id);
    }

    fn absorbed(self: *const Fusion, insn: *const Insn) bool {
        if (insn.id >= self.uses.len) return false;
        const uses = self.uses[insn.id];
        return uses != 0 and uses != std.math.maxInt(u8) and self.imm_uses[insn.id] == uses;
    }
};

fn fixnum(val: u64) !Value {
    const signed: i64 = @bitCast(val);
    return Value.fromIntChecked(signed) orelse error.IntegerTooWideForFixnum;
}

fn floatImmediate(val: f64) Immediate {
    if (Value.flonumFromDouble(val)) |v| return .{ .imm = v };
    return .{ .float = val };
}

fn verify(insns: []const LirInsn) !void {
    var slots: ?Slot = null;
    var pushed: ?u16 = null;
    var arg_depth: usize = 0;

    for (insns) |insn| {
        switch (insn) {
            .jump => |x| {
                if (x.target >= insns.len) return error.BadTarget;
            },
            inline .brif, .brcmp, .brcmpi => |x| {
                if (x.truthy >= insns.len or x.falsy >= insns.len) return error.BadTarget;
            },
            .pushframe, .popframe => |f| {
                if (slots) |s| {
                    if (s != f.slots) return error.FrameSizeMismatch;
                } else slots = f.slots;
            },
            .ldrslot => |x| {
                if (x.slot >= (slots orelse return error.SlotBeforeFrame)) return error.SlotOutOfFrame;
            },
            .strslot => |x| {
                if (x.slot >= (slots orelse return error.SlotBeforeFrame)) return error.SlotOutOfFrame;
            },
            .pushregs => |x| {
                if (arg_depth != 0) return error.ArgsSpanSurvivorRun;
                if (pushed != null) return error.NestedSurvivorRun;
                pushed = x.mask;
            },
            .popregs => |x| try popSurvivors(&pushed, x.mask, arg_depth),
            .pusharg => arg_depth += 1,
            .pushcount => arg_depth += 1,
            .dropargs => |x| if (!x.dynamic) {
                if (arg_depth < x.count + 1) return error.DropWithoutPush;
                arg_depth -= x.count + 1;
            },
            .binop, .binopi, .cget, .cgeti, .cset, .isa => {},
            else => if (insn.savedMask() != 0) try popSurvivors(&pushed, insn.savedMask(), arg_depth),
        }
    }
    if (pushed != null) return error.PushWithoutPop;
    if (arg_depth != 0) return error.PushWithoutPop;
}

fn popSurvivors(pushed: *?u16, mask: u16, arg_depth: usize) !void {
    if (arg_depth != 0) return error.ArgsSpanSurvivorRun;
    const want = pushed.* orelse return error.PopWithoutPush;
    if (want != mask) return error.PopDisagreesWithPush;
    pushed.* = null;
}

// The basic-block structure of a flat LIR sequence.
pub const BlockMap = struct {
    pub const Id = u32;
    pub const none: Id = std.math.maxInt(Id);

    /// Start pc of each block in ascending order, with `insns.len` as a sentinel.
    starts: []const u32,
    block_of: []const Id,
    catches: []const CatchEntry,

    pub fn of(mem: std.mem.Allocator, insns: []const LirInsn, catches: []const CatchEntry) !BlockMap {
        std.debug.assert(insns.len > 0);

        const leader = try mem.alloc(bool, insns.len);
        @memset(leader, false);
        leader[0] = true;
        for (insns, 0..) |insn, pc| {
            const next = pc + 1;
            switch (insn) {
                .jump => |x| {
                    leader[x.target] = true;
                    if (next < insns.len) leader[next] = true;
                },
                inline .brif, .brcmp, .brcmpi => |x| {
                    leader[x.truthy] = true;
                    leader[x.falsy] = true;
                    if (next < insns.len) leader[next] = true;
                },
                .leave, .throw => if (next < insns.len) {
                    leader[next] = true;
                },
                else => {},
            }
        }
        for (catches) |c| leader[c.handler_pc] = true;

        var starts: std.ArrayList(u32) = .empty;
        const block_of = try mem.alloc(Id, insns.len);
        for (leader, 0..) |is_leader, pc| {
            block_of[pc] = none;
            if (!is_leader) continue;
            block_of[pc] = @intCast(starts.items.len);
            try starts.append(mem, @intCast(pc));
        }
        try starts.append(mem, @intCast(insns.len));

        return .{ .starts = starts.items, .block_of = block_of, .catches = catches };
    }

    pub fn count(self: *const BlockMap) usize {
        return self.starts.len - 1;
    }

    pub fn startOf(self: *const BlockMap, b: Id) u32 {
        return self.starts[b];
    }

    pub fn endOf(self: *const BlockMap, b: Id) u32 {
        return self.starts[b + 1];
    }

    pub fn blockAt(self: *const BlockMap, pc: u32) Id {
        return self.block_of[pc];
    }

    pub fn handlerOf(self: *const BlockMap, pc: u32) ?u32 {
        for (self.catches) |c| {
            if (pc >= c.start_pc and pc < c.end_pc) return c.handler_pc;
        }
        return null;
    }

    // Get successors of `b`
    pub fn successorsOf(self: *const BlockMap, insns: []const LirInsn, b: Id) !Successors {
        var out: Successors = .{};
        const end = self.endOf(b);
        switch (insns[end - 1]) {
            .jump => |x| try out.add(self, x.target),
            inline .brif, .brcmp, .brcmpi => |x| {
                try out.add(self, x.truthy);
                try out.add(self, x.falsy);
            },
            .leave, .throw => {},
            else => if (end < insns.len) try out.add(self, end),
        }
        return out;
    }

    pub const Successors = struct {
        buf: [2]Id = undefined,
        len: u8 = 0,

        fn add(self: *Successors, map: *const BlockMap, pc: u32) !void {
            const b = map.blockAt(pc);
            if (b == none) return error.TargetNotBlockStart;
            self.buf[self.len] = b;
            self.len += 1;
        }

        pub fn slice(self: *const Successors) []const Id {
            return self.buf[0..self.len];
        }
    };
};

const Congruence = struct {
    classes: UnionFind(ir.InstructionId),

    fn of(mem: std.mem.Allocator, vlir: *const VLirFunction) !Congruence {
        var classes = try UnionFind(ir.InstructionId).init(mem, vlir.vreg_count);
        for (vlir.blocks) |b| {
            for (b.insns.items) |insn| {
                if (insn == .mov and insn.mov.dst == .vreg and insn.mov.src == .vreg) {
                    classes.unite(insn.mov.src.vreg, insn.mov.dst.vreg);
                }
            }
        }
        classes.flatten();
        return .{ .classes = classes };
    }

    pub fn classOf(self: *const Congruence, id: ir.InstructionId) ir.InstructionId {
        return self.classes.classOf(id);
    }
};

const Checker = struct {
    const BlockId = BlockMap.Id;

    /// A location's symbolic contents.
    ///
    /// This is a lattice where unknown is the top (we don't know the value),
    /// the middle is a vreg, and the bottom is "conflicted", which means we
    /// saw conflicting vregs as values.
    const Sym = enum(ir.InstructionId) {
        conflicted = std.math.maxInt(ir.InstructionId),
        unknown = std.math.maxInt(ir.InstructionId) - 1,
        _,

        fn of(id: ir.InstructionId) Sym {
            std.debug.assert(id < @backingInt(Sym.unknown));
            return @fromBackingInt(@intCast(id));
        }

        fn meet(a: Sym, b: Sym) Sym {
            if (a == .unknown) return b;
            if (b == .unknown) return a;
            return if (a == b) a else .conflicted;
        }

        fn label(self: Sym, buf: []u8) []const u8 {
            return switch (self) {
                .unknown => "nothing",
                .conflicted => "two different values",
                else => std.fmt.bufPrint(buf, "v{d}", .{@backingInt(self)}) catch "v?",
            };
        }
    };

    insns: []const LirInsn,
    symbols: []const SymbolicIr,
    congruence: Congruence,
    blocks: BlockMap,
    states: []Sym,
    width: usize, // number of regs + stack slots used
    queued: []bool,
    checking: bool = false,
    blame: bool = true,
    incoming: []Sym,

    fn init(
        mem: std.mem.Allocator,
        insns: []const LirInsn,
        symbols: []const SymbolicIr,
        catches: []const CatchEntry,
        congruence: Congruence,
        slots: Slot,
        argc: u16,
    ) !Checker {
        std.debug.assert(insns.len == symbols.len);
        std.debug.assert(insns.len > 0);

        const blocks = try BlockMap.of(mem, insns, catches);

        const width = total_regs + @as(usize, slots);
        const self: Checker = .{
            .insns = insns,
            .symbols = symbols,
            .congruence = congruence,
            .blocks = blocks,
            .states = try mem.alloc(Sym, blocks.count() * width),
            .width = width,
            .queued = try mem.alloc(bool, blocks.count()),
            .incoming = try mem.alloc(Sym, argc),
        };
        @memset(self.states, .unknown);
        @memset(self.queued, false);
        @memset(self.incoming, .unknown);
        return self;
    }

    fn seedParams(self: *Checker, vlir: *const VLirFunction) void {
        if (vlir.blocks.len == 0) return;
        const entry = &vlir.blocks[0];
        std.debug.assert(entry.entry);
        for (entry.insns.items) |insn| {
            switch (insn) {
                .mov => |m| {
                    if (m.dst == .vreg and m.src == .preg) {
                        regsOf(self.stateOf(0))[m.src.preg] = self.sym(m.dst.vreg);
                    } else break;
                },
                .ldrarg => |x| {
                    if (x.dst == .vreg) {
                        self.incoming[x.back - 1] = self.sym(x.dst.vreg);
                    } else break;
                },
                else => break,
            }
        }
    }

    fn stateOf(self: *const Checker, b: BlockId) []Sym {
        return self.states[b * self.width ..][0..self.width];
    }

    fn regsOf(state: []Sym) []Sym {
        return state[0..total_regs];
    }

    fn slotsOf(state: []Sym) []Sym {
        return state[total_regs..];
    }

    fn sym(self: *const Checker, id: ir.InstructionId) Sym {
        return Sym.of(self.congruence.classOf(id));
    }

    fn read(self: *const Checker, pc: u32, operand: Operand, regs: []const Sym) !void {
        if (!self.checking) return;

        const want = self.sym(operand.orig);
        const got = regs[operand.reg];
        if (got == want) return;

        var rbuf: [32]u8 = undefined;
        var wbuf: [32]u8 = undefined;
        var gbuf: [32]u8 = undefined;
        if (self.blame) std.log.err(
            "regalloc check: pc {d} ({s}) reads {s}, which should hold {s} but holds {s}",
            .{
                pc,
                @tagName(self.insns[pc]),
                regLabel(operand.reg, &rbuf),
                want.label(&wbuf),
                got.label(&gbuf),
            },
        );
        return switch (got) {
            .unknown => error.ReadUnestablished,
            .conflicted => error.ReadConflicted,
            else => error.ReadWrongValue,
        };
    }

    fn regLabel(reg: Reg, buf: []u8) []const u8 {
        var w = std.Io.Writer.fixed(buf);
        writeReg(reg, &w) catch return "r?";
        return w.buffered();
    }

    fn step(self: *const Checker, mem: std.mem.Allocator, pc: u32, state: []Sym, stack: *std.ArrayList(Sym)) !void {
        const insn = self.insns[pc];
        const regs = regsOf(state);
        const slots = slotsOf(state);

        switch (self.symbols[pc]) {
            .move => {
                const x = insn.mov;
                regs[x.dst] = regs[x.src];
            },
            .spill => switch (insn) {
                .strslot => |x| slots[x.slot] = regs[x.src],
                .pushregs => |x| {
                    var buf: [total_regs]Reg = undefined;
                    for (expandMask(x.mask, &buf)) |r| try stack.append(mem, regs[r]);
                },
                else => unreachable,
            },
            .reload => switch (insn) {
                .ldrslot => |x| regs[x.dst] = slots[x.slot],
                .ldrarg => |x| regs[x.dst] = self.incoming[x.back - 1],
                .popregs => |x| try popRegs(stack, regs, x.mask),
                else => unreachable,
            },
            .op => |op| {
                for (op.readList()) |operand| try self.read(pc, operand, regs);

                switch (insn) {
                    .pusharg => |x| try stack.append(mem, regs[x.src]),
                    .pushcount => try stack.append(mem, .unknown),
                    .dropargs => |x| if (!x.dynamic) {
                        if (stack.items.len < x.count + 1) return error.DropWithoutPush;
                        stack.items.len -= x.count + 1;
                    },
                    .binop, .binopi, .cget, .cgeti, .cset, .isa => {
                        const lost = insn.clobbered() & ~insn.savedMask();
                        for (regs, 0..) |*r, i| {
                            if ((lost >> @intCast(i)) & 1 != 0) r.* = .unknown;
                        }
                    },
                    else => {
                        const lost = insn.clobbered();
                        for (regs, 0..) |*r, i| {
                            if ((lost >> @intCast(i)) & 1 != 0) r.* = .unknown;
                        }
                    },
                }

                if (insn == .binop or insn == .binopi or insn == .cget or insn == .cgeti or insn == .cset or insn == .isa) {
                    if (op.write) |w| regs[w.reg] = self.sym(w.orig);
                } else {
                    if (op.write) |w| regs[w.reg] = self.sym(w.orig);
                    if (insn.savedMask() != 0) {
                        if (insn.savedMask() & (1 << ret) != 0) regs[ret_scratch] = regs[ret];
                        try popRegs(stack, regs, insn.savedMask());
                    }
                }
            },
        }
    }

    fn popRegs(stack: *std.ArrayList(Sym), regs: []Sym, mask: u16) !void {
        var buf: [total_regs]Reg = undefined;
        const saved = expandMask(mask, &buf);
        if (stack.items.len < saved.len) return error.PopWithoutPush;
        const from = stack.items.len - saved.len;
        for (saved, stack.items[from..]) |r, v| regs[r] = v;
        stack.items.len = from;
    }

    fn propagate(
        self: *Checker,
        mem: std.mem.Allocator,
        b: BlockId,
        state: []const Sym,
        work: *std.ArrayList(u32),
    ) !void {
        var moved = !self.queued[b];
        for (self.stateOf(b), state) |*dst, src| {
            const merged = Sym.meet(dst.*, src);
            if (merged != dst.*) {
                dst.* = merged;
                moved = true;
            }
        }
        if (!moved) return;
        self.queued[b] = true;
        try work.append(mem, b);
    }

    const Scratch = struct {
        cur: []Sym,
        raised: []Sym,
        stack: std.ArrayList(Sym) = .empty,
    };

    fn walk(
        self: *Checker,
        mem: std.mem.Allocator,
        b: u32,
        s: *Scratch,
        work: ?*std.ArrayList(u32),
    ) !void {
        @memcpy(s.cur, self.stateOf(b));
        @memset(s.raised, .unknown);
        s.stack.clearRetainingCapacity();

        const start = self.blocks.startOf(b);
        const end = self.blocks.endOf(b);
        const handler = self.blocks.handlerOf(start);

        for (start..end) |pc| {
            if (handler != null) {
                for (s.raised, s.cur) |*dst, src| dst.* = Sym.meet(dst.*, src);
            }
            try self.step(mem, @intCast(pc), s.cur, &s.stack);
        }

        if (s.stack.items.len != 0) return error.StackSpansBlocks;

        const w = work orelse return;

        if (handler) |pad| {
            @memset(regsOf(s.raised), .unknown);
            const to = self.blocks.blockAt(pad);
            if (to == BlockMap.none) return error.TargetNotBlockStart;
            try self.propagate(mem, to, s.raised, w);
        }

        const succs = try self.blocks.successorsOf(self.insns, b);
        for (succs.slice()) |succ| try self.propagate(mem, succ, s.cur, w);
    }

    /// walk a block, merge its exit state into each successor, re-queue whatever moved
    fn solve(self: *Checker, mem: std.mem.Allocator, s: *Scratch) !void {
        var work: std.ArrayList(BlockId) = .empty;
        try work.append(mem, 0);
        self.queued[0] = true;

        while (work.pop()) |b| try self.walk(mem, b, s, &work);
    }

    fn run(self: *Checker, mem: std.mem.Allocator) !void {
        var s: Scratch = .{
            .cur = try mem.alloc(Sym, self.width),
            .raised = try mem.alloc(Sym, self.width),
        };
        try self.solve(mem, &s);

        self.checking = true;
        for (0..self.blocks.count()) |b| {
            if (self.queued[b]) try self.walk(mem, @intCast(b), &s, null);
        }
    }
};

fn checkAllocation(
    mem: std.mem.Allocator,
    vlir: *const VLirFunction,
    argc: u16,
    frame: Frame,
    insns: []const LirInsn,
    symbols: []const SymbolicIr,
    catches: []const CatchEntry,
) !void {
    if (insns.len == 0) return;

    var scratch = std.heap.ArenaAllocator.init(mem);
    defer scratch.deinit();
    const a = scratch.allocator();

    var ck = try Checker.init(
        a,
        insns,
        symbols,
        catches,
        try Congruence.of(a, vlir),
        frame.slots,
        argc,
    );
    ck.seedParams(vlir);
    return ck.run(a);
}

pub fn dump(mem: std.mem.Allocator, func: *Function, w: *std.Io.Writer) !void {
    if (compile(mem, func)) |compiled| {
        defer compiled.deinit(mem);
        try printFunction(mem, func.getName(), compiled.insns, w);
    } else |err| {
        try w.print("function %{s}() {{\n    <error: {t}>\n}}\n\n", .{ func.getName(), err });
    }

    for (func.children) |child| try dump(mem, child, w);
}

pub fn dumpVLir(mem: std.mem.Allocator, func: *Function, origins: bool, w: *std.Io.Writer) !void {
    try func.dropGuards();
    try func.duplicateReturns();

    var vlir = try VLirFunction.fromHir(mem, func);
    defer vlir.deinit(mem);

    const pos_width = digits(vlir.insn_count);
    try w.print("function %{s}() {{\n", .{func.getName()});
    for (vlir.blocks) |b| {
        try w.print("block{d}:\n", .{b.id});
        for (b.insns.items, 0..) |insn, idx| {
            const pos = b.from + 2 + @as(u64, idx) * 2;
            try w.splatByteAll(' ', pos_width - digits(pos) + 2);
            try w.print("{d}   ", .{pos});
            if (!origins) {
                try printInsn(insn, w);
                try w.print("\n", .{});
                continue;
            }
            var buf: [512]u8 = undefined;
            var line = std.Io.Writer.fixed(&buf);
            printInsn(insn, &line) catch {
                try printInsn(insn, w);
                try w.print("\n", .{});
                continue;
            };
            const text = line.buffered();
            try w.writeAll(text);
            try w.splatByteAll(' ', (position_column -| text.len) + 1);
            if (func.origins) |table| {
                if (table.locate(b.origins.items[idx])) |loc| {
                    try w.print("; {f}\n", .{loc});
                } else {
                    try w.print("; -\n", .{});
                }
            } else {
                try w.print("; -\n", .{});
            }
        }
    }
    try w.print("}}\n\n", .{});

    for (func.children) |child| try dumpVLir(mem, child, origins, w);
}

pub fn printFunction(
    mem: std.mem.Allocator,
    name: []const u8,
    insns: []const LirInsn,
    w: *std.Io.Writer,
) !void {
    try printFunctionWith(mem, name, insns, null, w);
}

pub const Position = struct {
    path: []const u8,
    line: i32,
    column: u32,
};

pub fn printFunctionWith(
    mem: std.mem.Allocator,
    name: []const u8,
    insns: []const LirInsn,
    positions: ?[]const ?Position,
    w: *std.Io.Writer,
) !void {
    try w.print("function %{s}() {{\n", .{name});
    try printBody(mem, insns, positions, w);
    try w.print("}}\n\n", .{});
}

const position_column = 40;

fn printBody(
    mem: std.mem.Allocator,
    insns: []const LirInsn,
    positions: ?[]const ?Position,
    w: *std.Io.Writer,
) !void {
    const targeted = try mem.alloc(bool, insns.len);
    defer mem.free(targeted);
    @memset(targeted, false);
    for (insns) |insn| {
        switch (insn) {
            .jump => |x| targeted[x.target] = true,
            inline .brif, .brcmp, .brcmpi => |x| {
                targeted[x.truthy] = true;
                targeted[x.falsy] = true;
            },
            else => {},
        }
    }

    const pos_width = digits(insns.len);
    for (insns, 0..) |insn, i| {
        try w.print("{s}", .{if (targeted[i]) ">" else " "});
        try w.splatByteAll(' ', pos_width - digits(i) + 2);
        try w.print("{d}   ", .{i});

        const all = positions orelse {
            try printInsn(insn, w);
            try w.print("\n", .{});
            continue;
        };

        var buf: [512]u8 = undefined;
        var line = std.Io.Writer.fixed(&buf);
        printInsn(insn, &line) catch {
            try printInsn(insn, w);
            try w.print("\n", .{});
            continue;
        };
        const text = line.buffered();
        try w.writeAll(text);
        try w.splatByteAll(' ', (position_column -| text.len) + 1);
        if (all[i]) |pos| {
            try w.print("; {s}:{d}:{d}\n", .{ pos.path, pos.line, pos.column });
        } else {
            try w.print("; -\n", .{});
        }
    }
}

fn digits(n: usize) usize {
    var d: usize = 1;
    var v = n;
    while (v >= 10) : (v /= 10) d += 1;
    return d;
}

const mnemonic_width = blk: {
    var max = 0;
    for (@typeInfo(LirInsn).@"union".field_names) |n| max = @max(max, n.len);
    break :blk max + 1;
};

pub fn printInsn(insn: anytype, w: *std.Io.Writer) !void {
    const T = @TypeOf(insn);
    try mnemonic(w, @tagName(insn));

    switch (insn) {
        inline .alen, .ldrealcls => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .mov => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .ldrslot => |x| {
            try writeReg(x.dst, w);
            try w.print(", [{d}]", .{x.slot});
        },
        .strslot => |x| {
            try w.print("[{d}], ", .{x.slot});
            try writeReg(x.src, w);
        },
        .ldrcref => |x| try writeReg(x.dst, w),
        .ldrself => |x| try writeReg(x.dst, w),
        .ldrfrozencore => |x| try writeReg(x.dst, w),
        .ldrrootcbase => |x| try writeReg(x.dst, w),
        .ldrblock => |x| {
            try writeReg(x.dst, w);
            if (x.maybe_bmethod) try w.print(", maybe_bmethod", .{});
        },
        .ldrimm => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            switch (x.val) {
                .imm => |v| try writeValue(v, w),
                .str => |b| try w.print("\"{f}\"", .{std.zig.fmtString(b.bytes)}),
                .big => |b| try w.print("{s}big{any}", .{ if (b.negative) "-" else "", b.digits }),
                .float => |d| try w.print("{d}", .{d}),
                .encoding => |e| try w.print("{s}", .{encoding.name(e)}),
                .regexp => |r| try w.print("/{s}/{s}{s}{s}", .{
                    r.bytes,
                    if (r.options.multiline) "m" else "",
                    if (r.options.ignorecase) "i" else "",
                    if (r.options.extended) "x" else "",
                }),
                .array => |a| {
                    try w.print("[", .{});
                    for (a, 0..) |el, idx| {
                        if (idx > 0) try w.print(", ", .{});
                        try el.write(w);
                    }
                    try w.print("]", .{});
                },
                .range => |r| try r.write(w),
                .class, .method => |n| try w.print("{s}", .{n}),
            }
        },
        .dup => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {s}", .{@tagName(x.layout)});
        },
        .toregexp => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {d}", .{@as(u8, @bitCast(x.options))});
        },
        .anytostring => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.str, w);
        },
        .concatstring => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .ldrsym => |x| {
            try writeReg(x.dst, w);
            try w.print(", :{s}", .{x.name});
        },
        .ldrconst => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.owner, w);
            try w.print(", %{s}", .{x.name});
        },
        .defined => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.on, w);
            try w.print(", ", .{});
            try writeReg(x.caller, w);
            try w.print(", %{s} ({s})", .{ x.what, @tagName(x.kind) });
        },
        .strconst => |x| {
            try writeReg(x.owner, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.src, w);
        },
        .tst => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .eql => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .gte => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .gt => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .lte => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .lt => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .not => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .intern => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .allocate => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .istype => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {f}", .{x.types});
            if (x.class) |k| {
                try w.print(" or kind of ", .{});
                try writeReg(k, w);
            }
        },
        .checktype => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {f}", .{x.types});
        },
        .checkcmp => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .checkenc => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", ", .{});
            try writeReg(x.other, w);
        },
        .checkdecl => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {f}", .{x.types});
            if (x.class) |k| {
                try w.print(" or kind of ", .{});
                try writeReg(k, w);
            }
            if (x.bound_type) |t| {
                try w.print(" or type argument ", .{});
                try writeReg(t, w);
            }
        },
        .ldrboundtype => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", {d}", .{x.index});
        },
        .ldrselfboundtype => |x| {
            try writeReg(x.dst, w);
            try w.print(", {d}", .{x.index});
        },
        .fixsign => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        inline .add, .sub, .mul, .div, .mod, .bitand, .bitor, .bitxor, .shl, .shr => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        inline .satadd, .addi, .subi => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(", {d}", .{x.imm});
        },
        .defmethod => |x| try w.print("%{s}", .{x.name}),
        .defsmethod => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
            try w.print(", %{s}", .{x.name});
        },
        .defclass => |x| {
            try writeReg(x.cbase, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.super, w);
        },
        .defsclass => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
        },
        .defmodule => |x| {
            try writeReg(x.cbase, w);
            try w.print(", %{s}, ", .{x.name});
            try writeReg(x.cref, w);
        },
        .ldrcbase => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
        },
        .makeblock => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.self, w);
            try w.print(", ", .{});
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.ep, w);
        },
        .escape_env => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cur, w);
        },
        .escape_block => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.cur, w);
        },
        .checkblock, .ldrblockself => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .invokeblock => |x| try w.print("argc={d}{s}{s}{s}", .{ x.argc, if (x.pair) ", pair" else "", if (x.splat) ", splat" else "", if (x.kwsplat) ", kwsplat" else "" }),
        .call => |x| {
            try w.print("\"{s}\", argc={d}", .{ x.name, x.argc });
            if (x.has_block) try w.print(", block", .{});
            if (x.super) try w.print(", super", .{});
            if (x.vcall) try w.print(", vcall", .{});
            if (x.static) |class| try w.print(", static={s}", .{class});
            if (x.final) |class| try w.print(", final={s}", .{class});
            if (x.simple) try w.print(", simple", .{});
            if (x.recv_self) try w.print(", self", .{});
        },
        .invokebuiltin => |x| try w.print("#{d}, argc={d}", .{ x.index, x.argc }),
        .pushregs, .popregs => |x| {
            var buf: [total_regs]Reg = undefined;
            try writeRegList(expandMask(x.mask, &buf), w);
        },
        .pushframe, .popframe => |f| {
            try w.print("slots={d}", .{f.slots});
            if (f.preserved.len > 0) {
                try w.print(", preserved=", .{});
                try writeRegList(f.preserved, w);
            }
        },
        .jump => |x| try writeTarget(T, x.target, w),
        .brif => |x| {
            try writeReg(x.cond, w);
            try w.print(", ", .{});
            try writeTarget(T, x.truthy, w);
            try w.print(", ", .{});
            try writeTarget(T, x.falsy, w);
        },
        .brcmp => |x| {
            try w.print("{s} ", .{@tagName(x.kind)});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
            try w.print(", ", .{});
            try writeTarget(T, x.truthy, w);
            try w.print(", ", .{});
            try writeTarget(T, x.falsy, w);
        },
        .brcmpi => |x| {
            try w.print("{s} ", .{@tagName(x.kind)});
            try writeReg(x.lhs, w);
            try w.print(", {d}, ", .{x.imm});
            try writeTarget(T, x.truthy, w);
            try w.print(", ", .{});
            try writeTarget(T, x.falsy, w);
        },
        .leave => |x| try writeReg(x.src, w),
        .throw => |x| {
            try writeReg(x.src, w);
            switch (x.kind) {
                .@"return" => |depth| try w.print(", return depth={d}", .{depth}),
                inline .class_return, .sclass_return => |depth, tag| try w.print(", {s} depth={d}", .{ @tagName(tag), depth }),
                .@"break" => try w.print(", break", .{}),
            }
        },
        .ldrep => |x| {
            try writeReg(x.dst, w);
            try w.print(", depth={d}", .{x.depth});
        },
        .ldrlocal => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.ep, w);
            try w.print(", [{d}]", .{x.offset});
        },
        .strlocal => |x| {
            try writeReg(x.ep, w);
            try w.print(", [{d}], ", .{x.offset});
            try writeReg(x.src, w);
        },
        .ldrexc => |x| try writeReg(x.dst, w),
        .strexc => |x| try writeReg(x.src, w),
        .newhash => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.size, w);
        },
        .newarray => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.size, w);
        },
        .newrange => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.begin, w);
            try w.print(", ", .{});
            try writeReg(x.end, w);
        },
        .ldrglobal, .ldrrglobal => |x| {
            try writeReg(x.dst, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .strglobal => |x| {
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .ashl => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.value, w);
        },
        .aset, .hset => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
            try w.print(", ", .{});
            try writeReg(x.value, w);
        },
        .aget => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
        },
        .hget => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
        },
        .cget => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
        },
        .cgeti => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", {d}", .{x.imm});
        },
        .isa => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.mod, w);
            try w.print(", {s}", .{if (x.kind_of) "kind_of?" else "is_a?"});
        },
        .binop => |x| {
            try w.print("{s}, ", .{x.kind.methodName()});
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", ", .{});
            try writeReg(x.rhs, w);
        },
        .binopi => |x| {
            try w.print("{s}, ", .{x.kind.methodName()});
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.lhs, w);
            try w.print(", {d}", .{x.imm});
        },
        .cset => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.key, w);
            try w.print(", ", .{});
            try writeReg(x.value, w);
        },
        .alias => |x| {
            try writeReg(x.cref, w);
            try w.print(", ", .{});
            try writeReg(x.new_name, w);
            try w.print(", ", .{});
            try writeReg(x.old_name, w);
            if (x.lock != .none) try w.print(", @{s}", .{@tagName(x.lock)});
        },
        .strivar => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .strclsivar => |x| {
            try writeReg(x.recv, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .ldrivar => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .bindtype => |x| {
            try writeReg(x.obj, w);
            if (x.class) |k| {
                try w.print(", ", .{});
                try writeReg(k, w);
            }
            try w.print(", {f}, {d}/{d}", .{ x.atoms, x.index, x.count });
        },
        .isbuiltin => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(" (\"{s}\", {t})", .{ x.name, x.owner });
        },
        .strselfivar => |x| {
            try writeReg(x.src, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .ldrselfivar => |x| {
            try writeReg(x.dst, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .ldrclsivar => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.recv, w);
            try w.print(" (\"{s}\")", .{x.name});
        },
        .pusharg => |x| try writeReg(x.src, w),
        .pushcount => |x| try w.print("{d}", .{x.count}),
        .ldrarg => |x| {
            try writeReg(x.dst, w);
            try w.print(", fp-{d}", .{x.back});
        },
        .dropargs => |x| try w.print("{d}{s}", .{ x.count, if (x.dynamic) " dynamic" else "" }),
        .ldrlayout => |x| try writeReg(x.dst, w),
        .paramgiven => |x| {
            try writeReg(x.dst, w);
            try w.print(", ", .{});
            try writeReg(x.src, w);
        },
        .gather_rest => |x| {
            try writeReg(x.dst, w);
            try w.print(", first={d}, layout=", .{x.first});
            try writeReg(x.layout, w);
        },
    }
    if (insn.savedMask() != 0) {
        var buf: [total_regs]Reg = undefined;
        try w.print(", pops=", .{});
        try writeRegList(expandMask(insn.savedMask(), &buf), w);
    }
}

fn mnemonic(w: *std.Io.Writer, name: []const u8) !void {
    try w.print("{s}", .{name});
    try w.splatByteAll(' ', if (name.len >= mnemonic_width) 1 else mnemonic_width - name.len);
}

fn writeTarget(comptime T: type, target: Target, w: *std.Io.Writer) !void {
    if (T == VLirInsn) return w.print("block{d}", .{target});
    return w.print("@{d}", .{target});
}

fn writeReg(reg: anytype, w: *std.Io.Writer) !void {
    if (@TypeOf(reg) == Location) {
        return switch (reg) {
            .vreg => |v| w.print("v{d}", .{v}),
            .preg => |r| writeReg(r, w),
            .slot => |s| w.print("[{d}]", .{s}),
        };
    }
    return switch (reg) {
        reload_a => w.print("reload_a", .{}),
        reload_b => w.print("reload_b", .{}),
        reload_c => w.print("reload_c", .{}),
        else => w.print("r{d}", .{reg}),
    };
}

fn writeRegList(regs: []const Reg, w: *std.Io.Writer) !void {
    try w.print("{{", .{});
    for (regs, 0..) |reg, i| {
        if (i > 0) try w.print(", ", .{});
        try writeReg(reg, w);
    }
    try w.print("}}", .{});
}

fn writeValue(val: Value, w: *std.Io.Writer) !void {
    if (val.isFixnum()) return w.print("{d}", .{val.toInt()});
    return switch (val) {
        .qnil => w.print("nil", .{}),
        .qtrue => w.print("true", .{}),
        .qfalse => w.print("false", .{}),
        else => w.print("0x{x}", .{val.raw()}),
    };
}

test "BlockMap splits a sequence at its leaders" {
    const mem = std.testing.allocator;
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 0, .preserved = &.{} } }, // 0
        .{ .brif = .{ .cond = 0, .truthy = 2, .falsy = 3 } }, // 1
        .{ .jump = .{ .target = 3 } }, // 2  — a target
        .{ .popframe = .{ .slots = 0, .preserved = &.{} } }, // 3  — a target
        .{ .leave = .{ .src = 0 } }, // 4
    };

    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const map = try BlockMap.of(arena.allocator(), &insns, &.{});

    // Three blocks: the entry through the branch, the `jump`, and the exit.
    try std.testing.expectEqual(3, map.count());
    try std.testing.expectEqual(0, map.startOf(0));
    try std.testing.expectEqual(2, map.endOf(0));
    try std.testing.expectEqual(2, map.startOf(1));
    try std.testing.expectEqual(3, map.startOf(2));
    try std.testing.expectEqual(5, map.endOf(2));

    // A pc inside a block starts none of them.
    try std.testing.expectEqual(BlockMap.none, map.blockAt(1));
    try std.testing.expectEqual(BlockMap.none, map.blockAt(4));

    const entry = try map.successorsOf(&insns, 0);
    try std.testing.expectEqualSlices(BlockMap.Id, &.{ 1, 2 }, entry.slice());

    const middle = try map.successorsOf(&insns, 1);
    try std.testing.expectEqualSlices(BlockMap.Id, &.{2}, middle.slice());

    // A `leave` leaves the function rather than another block.
    const exit = try map.successorsOf(&insns, 2);
    try std.testing.expectEqual(0, exit.slice().len);
}

test "BlockMap starts a block at a landing pad nothing branches to" {
    const mem = std.testing.allocator;
    // Straight line: nothing branches anywhere, so without the catch table the whole
    // sequence is one block and pc 2 is in the middle of it.
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 0, .preserved = &.{} } }, // 0
        .{ .ldrimm = .{ .dst = 0, .val = .{ .imm = .qnil } } }, // 1
        .{ .ldrexc = .{ .dst = 0 } }, // 2 — the pad
        .{ .leave = .{ .src = 0 } }, // 3
    };
    const catches = [_]CatchEntry{.{ .start_pc = 0, .end_pc = 2, .handler_pc = 2 }};

    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();

    const plain = try BlockMap.of(arena.allocator(), &insns, &.{});
    try std.testing.expectEqual(1, plain.count());

    // An unwind is the only way in, so the catch row is the only thing that marks it.
    const map = try BlockMap.of(arena.allocator(), &insns, &catches);
    try std.testing.expectEqual(2, map.count());
    try std.testing.expectEqual(1, map.blockAt(2));
    try std.testing.expectEqual(@as(?u32, 2), map.handlerOf(map.startOf(0)));
    // The pad is outside the range it handles, so it is not its own handler.
    try std.testing.expectEqual(@as(?u32, null), map.handlerOf(map.startOf(1)));
}

test "verify accepts resolved targets and a balanced frame" {
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 2, .preserved = &.{} } },
        .{ .brif = .{ .cond = 0, .truthy = 2, .falsy = 3 } },
        .{ .jump = .{ .target = 3 } },
        .{ .popframe = .{ .slots = 2, .preserved = &.{} } },
        .{ .leave = .{ .src = 0 } },
    };
    try verify(&insns);
}

test "verify rejects a target lowering never resolved" {
    const insns = [_]LirInsn{
        .{ .jump = .{ .target = unresolved } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.BadTarget, verify(&insns));
}

test "verify rejects a teardown that disagrees with its setup" {
    const insns = [_]LirInsn{
        .{ .pushframe = .{ .slots = 3, .preserved = &.{} } },
        .{ .popframe = .{ .slots = 2, .preserved = &.{} } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.FrameSizeMismatch, verify(&insns));
}

test "compile lowers to a flat LIR with resolved targets" {
    const allocator = std.testing.allocator;

    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo x
        \\   if x
        \\     1
        \\   else
        \\     2
        \\   end
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    try std.testing.expect(insns.len > 0);
    const framed = insns[0] == .pushframe;

    var teardowns: usize = 0;
    var leaves: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .popframe => teardowns += 1,
            .leave, .throw => leaves += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(if (framed) leaves else 0, teardowns);
    try std.testing.expect(leaves > 0);
}

test "compile sequentializes a phi swap with a virtual temp register" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var movs: usize = 0;
    var spare_uses: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .mov => |x| {
                movs += 1;
                if (x.dst == parcopy_spare or x.src == parcopy_spare) spare_uses += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(0, spare_uses);
    try std.testing.expect(movs >= 3);
}

test "compile splits a critical edge into a stub" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ while a > 0
        \\   t = a
        \\   a = b
        \\   b = t
        \\   next if a == 5
        \\   puts a
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var brif_target: ?Target = null;
    for (insns) |insn| {
        if (insn == .brif) brif_target = insn.brif.truthy;
    }
    const stub = brif_target orelse return error.NoBrif;
    try std.testing.expect(insns[stub] == .mov);

    var i = stub;
    while (insns[i] == .mov) i += 1;
    try std.testing.expect(insns[i] == .jump);

    try std.testing.expect(stub > 0);
    try std.testing.expectEqual(insns.len, i + 1);
}

test "verify rejects a pop that disagrees with its pushregs" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .call = .{ .name = "puts", .argc = 2, .saved = 0b110 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PopDisagreesWithPush, verify(&insns));
}

test "verify rejects a pushregs nothing pops" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .call = .{ .name = "puts", .argc = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PushWithoutPop, verify(&insns));
}

test "verify rejects a call popping with nothing pushed" {
    const insns = [_]LirInsn{
        .{ .call = .{ .name = "puts", .argc = 2, .saved = 0b011 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PopWithoutPush, verify(&insns));
}

test "verify rejects an overflow arg push nothing drops" {
    const insns = [_]LirInsn{
        .{ .pusharg = .{ .src = 3 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.PushWithoutPop, verify(&insns));
}

test "verify rejects dropping more overflow args than were pushed" {
    const insns = [_]LirInsn{
        .{ .pusharg = .{ .src = 3 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        .{ .dropargs = .{ .count = 2 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.DropWithoutPush, verify(&insns));
}

test "verify rejects popping survivors while overflow args are still up" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .pusharg = .{ .src = 2 } },
        .{ .call = .{ .name = "wide", .argc = 9 } },
        // Missing `dropargs` before the survivor pop.
        .{ .popregs = .{ .mask = 0b011 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.ArgsSpanSurvivorRun, verify(&insns));
}

test "verify rejects a call popping its survivors from under its overflow args" {
    const insns = [_]LirInsn{
        .{ .pushregs = .{ .mask = 0b011 } },
        .{ .pusharg = .{ .src = 2 } },
        .{ .pushcount = .{ .count = 1 } },
        .{ .call = .{ .name = "wide", .argc = 9, .saved = 0b011 } },
        .{ .dropargs = .{ .count = 1 } },
        .{ .leave = .{ .src = 0 } },
    };
    try std.testing.expectError(error.ArgsSpanSurvivorRun, verify(&insns));
}

fn indexOf(insns: []const LirInsn, tag: std.meta.Tag(LirInsn)) !usize {
    for (insns, 0..) |insn, i| {
        if (@as(std.meta.Tag(LirInsn), insn) == tag) return i;
    }
    return error.TagNotFound;
}

fn dstOfConst(insns: []const LirInsn, val: Value) !Reg {
    for (insns) |insn| {
        switch (insn) {
            .ldrimm => |x| if (x.val == .imm and x.val.imm == val) return x.dst,
            else => {},
        }
    }
    return error.ConstNotFound;
}

fn pushedRegs(insns: []const LirInsn, at: usize, buf: []Reg) []Reg {
    return expandMask(insns[at].pushregs.mask, buf);
}

test "a call on self takes its receiver from the frame" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ puts x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    try std.testing.expect(insns[try indexOf(insns, .call)].call.recv_self);
    try std.testing.expectError(error.TagNotFound, indexOf(insns, .ldrself));
}

test "an ivar of self is read and written through the frame" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ @x = 1
        \\ foo
        \\ @x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    _ = try indexOf(insns, .strselfivar);
    _ = try indexOf(insns, .ldrselfivar);
    try std.testing.expectError(error.TagNotFound, indexOf(insns, .ldrself));
}

test "declared-type checks on self read it from the frame" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileSealedScope(allocator, "test",
        \\ #: [E]
        \\ class Box
        \\   #: (E) -> void
        \\   def put(x)
        \\     @x = x
        \\   end
        \\ end
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg.children[0].children[0]);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    _ = try indexOf(insns, .ldrselfboundtype);
    try std.testing.expectError(error.TagNotFound, indexOf(insns, .ldrself));
}

test "self used as a value is loaded from the frame" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ puts self
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    try std.testing.expect(insns[try indexOf(insns, .call)].call.recv_self);
    _ = try indexOf(insns, .ldrself);
}

test "compile saves exactly the registers a call site would destroy" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ puts 2
        \\ puts x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var buf: [total_regs]Reg = undefined;
    const save = pushedRegs(insns, try indexOf(insns, .pushregs), &buf);

    try std.testing.expectEqual(@as(usize, 1), save.len);

    try std.testing.expectEqual(save[0], try dstOfConst(insns, try fixnum(1)));
    try std.testing.expect(std.mem.indexOfScalar(Reg, save, try dstOfConst(insns, try fixnum(2))) == null);

    var runs: usize = 0;
    for (insns) |insn| {
        if (insn == .pushregs) runs += 1;
    }
    try std.testing.expectEqual(1, runs);
}

fn builtinSaves(code: []const u8) !struct { saved: u16, x: Reg } {
    const allocator = std.testing.allocator;
    const cfg = try function_mod.compileBuiltinScope(allocator, "test", code);
    defer cfg.deinit();
    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;
    return .{
        .saved = insns[try indexOf(insns, .invokebuiltin)].invokebuiltin.saved,
        .x = try dstOfConst(insns, try fixnum(1)),
    };
}

test "compile saves only the argument window around a leaf primitive" {
    const leaf = try builtinSaves(
        \\ y = 2
        \\ x = 1
        \\ Primitive.rb_class_superclass(y)
        \\ puts x
    );
    try std.testing.expect(leaf.x != 0);
    try std.testing.expectEqual(0, leaf.saved);

    const reenters = try builtinSaves(
        \\ y = 2
        \\ x = 1
        \\ Primitive.rb_method_klass(y)
        \\ puts x
    );
    try std.testing.expectEqual(@as(u16, 1) << @intCast(reenters.x), reenters.saved);
}

test "compile pops a call's survivors in the call unless overflow args sit above them" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ puts 2
        \\ wide(1, 2, 3, 4, 5, 6, 7, 8, 9)
        \\ puts x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var fused: usize = 0;
    var explicit: usize = 0;
    for (insns, 0..) |insn, i| {
        if (insn != .pushregs) continue;
        const call = i + try indexOf(insns[i..], .call);
        const x = insns[call].call;
        if (x.argc > max_args) {
            try std.testing.expectEqual(0, x.saved);
            const drop = call + try indexOf(insns[call..], .dropargs);
            try std.testing.expectEqual(insn.pushregs.mask, insns[drop + 1].popregs.mask);
            explicit += 1;
        } else {
            try std.testing.expectEqual(insn.pushregs.mask, x.saved);
            fused += 1;
        }
    }
    try std.testing.expectEqual(1, fused);
    try std.testing.expectEqual(1, explicit);
}

test "compile leaves a parameter in the register it arrived in" {
    const allocator = std.testing.allocator;

    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .leave = .{ .src = arg(3) } },
    }, insns);
}

test "entryCopies moves a parameter that did not get its argument register" {
    const allocator = std.testing.allocator;

    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];
    try cfg.dropGuards();
    try cfg.duplicateReturns();

    var vlir = try VLirFunction.fromHir(allocator, cfg);
    defer vlir.deinit(allocator);
    var liveness = try vlir.analyze(allocator);
    defer liveness.deinit(allocator);
    var built = try vlir.buildIntervals(allocator, &liveness);
    defer built.deinit(allocator);
    // Clear the calling-convention hint so `c` takes r0 instead of r3.
    for (built.intervals) |*iv| iv.hint = null;
    const spills = try regalloc.linearScan(allocator, built.intervals, num_regs);
    try std.testing.expectEqual(0, spills);

    const compiled = try vlir.rewrite(allocator, cfg, built.intervals, spills, regalloc.SaveSets.empty);
    defer compiled.deinit(allocator);
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .mov = .{ .dst = 0, .src = arg(3) } },
        .{ .leave = .{ .src = 0 } },
    }, compiled.insns);
}

test "compile sequentializes an argument cycle through parcopy_spare" {
    const allocator = std.testing.allocator;

    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   c.bar b, a
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const c = try indexOf(insns, .call);
    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .mov = .{ .dst = arg(0), .src = arg(3) } },
        .{ .mov = .{ .dst = parcopy_spare, .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = arg(2) } },
        .{ .mov = .{ .dst = arg(2), .src = parcopy_spare } },
    }, insns[c - 4 .. c]);

    try std.testing.expect(parcopy_spare != ret_scratch);
}

test "compile handles two arguments reading one register" {
    const allocator = std.testing.allocator;

    const outer_cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo a, b, c
        \\   a.bar c, c
        \\ end
    );
    defer outer_cfg.deinit();
    const cfg = outer_cfg.children[0];

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const c = try indexOf(insns, .call);
    try std.testing.expectEqual(3, insns[c].call.argc);

    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .mov = .{ .dst = arg(2), .src = arg(3) } },
        .{ .mov = .{ .dst = arg(0), .src = arg(1) } },
        .{ .mov = .{ .dst = arg(1), .src = arg(3) } },
    }, insns[c - 3 .. c]);
}

test "compile gets a call result out of ret before restoring over it" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ y = x.foo
        \\ puts x
        \\ puts y
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const c = try indexOf(insns, .call);
    try std.testing.expect(insns[c].call.saved != 0);
    try std.testing.expect(insns[c + 1] == .mov);
    try std.testing.expectEqual(ret_scratch, insns[c + 1].mov.src);
    try std.testing.expect(insns[c].call.saved & (1 << ret) != 0);
}

fn insnLine(buf: []u8, op: []const u8, operands: []const u8) ![]const u8 {
    var w = std.Io.Writer.fixed(buf);
    try mnemonic(&w, op);
    try w.print("{s}", .{operands});
    return w.buffered();
}

test "dump renders scratch registers, register sets, and branch targets" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def swap a, b, c
        \\   c.bar b, a
        \\ end
        \\ a = 1
        \\ b = 2
        \\ while a.gt?(0)
        \\   t = a
        \\   a = b
        \\   b = t
        \\ end
        \\ puts b
    );
    defer cfg.deinit();

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try dump(allocator, cfg, &w);
    const text = w.buffered();

    var linebuf: [64]u8 = undefined;

    try std.testing.expect(std.mem.indexOf(u8, text, try insnLine(&linebuf, "mov", "reload_b, r1")) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, ", reload_a\n") != null);

    try std.testing.expect(std.mem.indexOf(u8, text, try insnLine(&linebuf, "pushregs", "{r0, r1}")) != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pops={r0, r1}") != null);

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;
    const target = insns[try indexOf(insns, .brif)].brif.truthy;

    var expected: [32]u8 = undefined;
    var ew = std.Io.Writer.fixed(&expected);
    try ew.print(">", .{});
    try ew.splatByteAll(' ', digits(insns.len) - digits(target) + 2);
    try ew.print("{d}   ", .{target});
    try std.testing.expect(std.mem.indexOf(u8, text, ew.buffered()) != null);
}

const SlotUse = struct { slot: Slot, kind: enum { ldrslot, strslot }, at: usize };

fn slotUses(mem: std.mem.Allocator, insns: []const LirInsn) ![]SlotUse {
    var uses: std.ArrayList(SlotUse) = .empty;
    errdefer uses.deinit(mem);
    for (insns, 0..) |insn, i| {
        switch (insn) {
            .ldrslot => |x| try uses.append(mem, .{ .slot = x.slot, .kind = .ldrslot, .at = i }),
            .strslot => |x| try uses.append(mem, .{ .slot = x.slot, .kind = .strslot, .at = i }),
            else => {},
        }
    }
    return uses.toOwnedSlice(mem);
}

test "a spilled value is stored where it is defined and reloaded where it is read" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ c = a + b
        \\ puts a
        \\ puts b
        \\ puts c
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const uses = try slotUses(allocator, insns);
    defer allocator.free(uses);

    try std.testing.expect(uses.len > 0);

    var stores: usize = 0;
    for (uses) |u| {
        if (u.kind != .strslot) continue;
        stores += 1;
        for (uses) |other| {
            if (other.slot != u.slot or other.at == u.at) continue;
            try std.testing.expect(other.kind == .ldrslot);
            try std.testing.expect(other.at > u.at);
        }
    }
    try std.testing.expect(stores > 0);

    for (uses) |u| {
        if (u.kind != .ldrslot) continue;
        var found = false;
        for (uses) |other| {
            if (other.kind == .strslot and other.slot == u.slot) found = true;
        }
        try std.testing.expect(found);
    }
}

test "a spilled call result is stored from ret_scratch once the call restores over ret" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ s = foo
        \\ t = foo
        \\ a = bar
        \\ b = baz
        \\ s.x t
        \\ s.x t
        \\ a + b
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var with_pops: usize = 0;
    for (insns, 0..) |insn, i| {
        if ((insn != .call and insn != .binop and insn != .binopi) or i + 1 == insns.len) continue;
        const next = insns[i + 1];
        if (next != .strslot) continue;
        if (insn.savedMask() & (1 << ret) != 0) {
            try std.testing.expectEqual(ret_scratch, next.strslot.src);
            with_pops += 1;
        } else {
            try std.testing.expectEqual(ret, next.strslot.src);
        }
    }
    try std.testing.expect(with_pops >= 1);
}

test "spill slots start above the env area" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def twice
        \\   yield
        \\   yield
        \\ end
        \\ sum = 0
        \\ acc = 5
        \\ twice { sum = sum + 1 }
        \\ sum + acc
    );
    defer cfg.deinit();

    try std.testing.expect(cfg.envSize() > 0);

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    const uses = try slotUses(allocator, insns);
    defer allocator.free(uses);
    try std.testing.expect(uses.len > 0);

    var top: Slot = 0;
    for (uses) |u| {
        try std.testing.expect(u.slot >= cfg.envSize());
        top = @max(top, u.slot + 1);
    }

    try std.testing.expectEqual(top, insns[0].pushframe.slots);

    for (insns) |insn| {
        switch (insn) {
            .ldrlocal => |x| try std.testing.expect(x.offset < cfg.envSize()),
            .strlocal => |x| try std.testing.expect(x.offset < cfg.envSize()),
            else => {},
        }
    }
}

test "a spilled call argument is reloaded straight into its argument register" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def seven a, b, c, d, e, f, g
        \\   a + b + c + d + e + f + g
        \\ end
        \\ s = 1
        \\ t = 2
        \\ u = 3
        \\ v = 4
        \\ w = 5
        \\ x = 6
        \\ y = 7
        \\ seven s, t, u, v, w, x, y
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 1);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var call_at: ?usize = null;
    for (insns, 0..) |insn, i| {
        if (insn == .call and insn.call.argc == max_args) call_at = i;
    }
    const c = call_at orelse return error.NoWideCall;

    var staged: usize = 0;
    var loads: usize = 0;
    var i = c;
    while (i > 0) {
        i -= 1;
        const dst = switch (insns[i]) {
            .ldrslot => |x| blk: {
                loads += 1;
                break :blk x.dst;
            },
            .mov => |x| x.dst,
            else => break,
        };
        staged += 1;
        try std.testing.expect(dst < max_args);
    }
    try std.testing.expectEqual(max_args - 1, staged);
    try std.testing.expectEqual(max_args - 2, loads);
}

test "Site hands out one scratch per distinct spilled operand and runs out loudly" {
    const allocator = std.testing.allocator;

    var intervals: [5]Interval = undefined;
    for (&intervals, 0..) |*iv, i| {
        iv.* = Interval.empty(i);
        try iv.addRange(allocator, i, i + 1);
        iv.setSpillSlot(i);
    }
    defer for (&intervals) |*iv| iv.deinit(allocator);

    intervals[4].spill_slot = null;
    intervals[4].assigned = 5;

    var out = LirAssembler.init(
        .{ .intervals = &intervals, .env_base = 10 },
        .{ .slots = 15, .preserved = &.{} },
        allocator,
        regalloc.SaveSets.empty,
    );
    defer out.deinit(allocator);

    var site: Site = .{ .mem = allocator, .out = &out };

    try std.testing.expectEqual(reload_a, try site.read(.{ .vreg = 0 }));
    try std.testing.expectEqual(reload_b, try site.read(.{ .vreg = 1 }));
    try std.testing.expectEqual(reload_c, try site.read(.{ .vreg = 2 }));
    try std.testing.expectEqual(reload_b, try site.read(.{ .vreg = 1 }));
    try std.testing.expectEqual(5, try site.read(.{ .vreg = 4 }));
    try std.testing.expectError(error.OutOfReloadRegisters, site.read(.{ .vreg = 3 }));

    try std.testing.expectEqualSlices(LirInsn, &.{
        .{ .ldrslot = .{ .dst = reload_a, .slot = 10 } },
        .{ .ldrslot = .{ .dst = reload_b, .slot = 11 } },
        .{ .ldrslot = .{ .dst = reload_c, .slot = 12 } },
    }, out.insns.items);
}

test "a phi swap with a spilled operand reloads and stores its slot cleanly" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ y = 2
        \\ n = 5
        \\ while n > 0
        \\   t = x
        \\   x = y
        \\   y = t
        \\   n = n - 1
        \\ end
        \\ x * 10 + y
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);
    const insns = compiled.insns;

    var loads: usize = 0;
    var stores: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .ldrslot => loads += 1,
            .strslot => stores += 1,
            else => {},
        }
    }
    try std.testing.expect(loads >= 1);
    try std.testing.expect(stores >= 1);
}

fn branchingScope(mem: std.mem.Allocator) !*Function {
    return function_mod.compileScope(mem, "test",
        \\ a = $a
        \\ if a
        \\   b = 2
        \\ else
        \\   b = 3
        \\ end
        \\ puts a
        \\ puts b
    );
}

test "lowering resolves each define_method to its child index" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def foo; end
        \\ def bar; end
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, num_regs);
    defer compiled.deinit(allocator);

    var seen = [_]bool{ false, false };
    for (compiled.insns) |insn| switch (insn) {
        .defmethod => |d| {
            try std.testing.expect(d.child < seen.len);
            seen[d.child] = true;
        },
        else => {},
    };
    try std.testing.expect(seen[0] and seen[1]);
}

test "a protected block gets a catch row, and neighbours sharing a handler share the row" {
    const allocator = std.testing.allocator;

    {
        const cfg = try branchingScope(allocator);
        defer cfg.deinit();
        cfg.blocks[1].handler = cfg.blocks[2];

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer compiled.deinit(allocator);

        try std.testing.expectEqual(1, compiled.catches.len);
        const row = compiled.catches[0];
        try std.testing.expect(row.start_pc < row.end_pc);
        try std.testing.expect(compiled.insns[row.end_pc - 1] == .jump);
        try std.testing.expect(compiled.insns[row.end_pc] != .jump);
        try std.testing.expect(row.end_pc <= row.handler_pc);
    }

    {
        const cfg = try branchingScope(allocator);
        defer cfg.deinit();
        cfg.blocks[1].handler = cfg.blocks[3];
        cfg.blocks[2].handler = cfg.blocks[3];

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer compiled.deinit(allocator);

        try std.testing.expectEqual(1, compiled.catches.len);
        try std.testing.expectEqual(compiled.catches[0].end_pc, compiled.catches[0].handler_pc);
    }
}

test "a value a landing pad reads is spilled even with registers to spare" {
    const allocator = std.testing.allocator;

    {
        const cfg = try branchingScope(allocator);
        defer cfg.deinit();

        const compiled = try compileWithRegs(allocator, cfg, num_regs);
        defer compiled.deinit(allocator);

        const uses = try slotUses(allocator, compiled.insns);
        defer allocator.free(uses);
        try std.testing.expectEqual(0, uses.len);
    }

    const cfg = try branchingScope(allocator);
    defer cfg.deinit();
    cfg.blocks[1].handler = cfg.blocks[2];

    const compiled = try compileWithRegs(allocator, cfg, num_regs);
    defer compiled.deinit(allocator);

    const uses = try slotUses(allocator, compiled.insns);
    defer allocator.free(uses);

    const handler_pc = compiled.catches[0].handler_pc;
    var stored_before: usize = 0;
    var loaded_in_pad: usize = 0;
    for (uses) |u| {
        if (u.kind == .strslot and u.at < handler_pc) stored_before += 1;
        if (u.kind == .ldrslot and u.at >= handler_pc) loaded_in_pad += 1;
    }
    try std.testing.expect(stored_before > 0);
    try std.testing.expect(loaded_in_pad > 0);
}

fn compileAll(mem: std.mem.Allocator, func: *Function, regs: usize, seen: *std.ArrayList(LirInsn)) !void {
    const compiled = try compileWithRegs(mem, func, regs);
    defer compiled.deinit(mem);
    try seen.appendSlice(mem, compiled.insns);
    for (func.children) |child| try compileAll(mem, child, regs, seen);
}

test "the checker covers overflow arguments, blocks and handler edges" {
    const allocator = std.testing.allocator;

    const cfg = try function_mod.compileScope(allocator, "test",
        \\ def wide(a, b, c, d, e, f, g, h, i)
        \\   a + i
        \\ end
        \\
        \\ def twice
        \\   yield 1
        \\   yield 2
        \\ end
        \\
        \\ begin
        \\   x = wide(1, 2, 3, 4, 5, 6, 7, 8, 9)
        \\   twice { |v| x = x + v }
        \\   x
        \\ rescue
        \\   0
        \\ end
    );
    defer cfg.deinit();

    for ([_]usize{ num_regs, 3, 2 }) |regs| {
        var seen: std.ArrayList(LirInsn) = .empty;
        defer seen.deinit(allocator);
        try compileAll(allocator, cfg, regs, &seen);

        var pushed = false;
        var dropped = false;
        var blocks = false;
        var reloaded = false;
        for (seen.items) |insn| {
            switch (insn) {
                .pusharg => pushed = true,
                .dropargs => dropped = true,
                .invokeblock => blocks = true,
                .ldrslot, .ldrarg => reloaded = true,
                else => {},
            }
        }
        try std.testing.expect(pushed);
        try std.testing.expect(dropped);
        try std.testing.expect(blocks);
        try std.testing.expect(reloaded);
    }

    const compiled = try compileWithRegs(allocator, cfg, num_regs);
    defer compiled.deinit(allocator);
    try std.testing.expect(compiled.catches.len > 0);
}

test "every lowered instruction carries the origin it was emitted for" {
    const allocator = std.testing.allocator;
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ if x > 0
        \\   x = x + 22
        \\ end
        \\ x
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);

    try std.testing.expectEqual(compiled.insns.len, compiled.origins.len);

    const table = cfg.origins.?;
    for (compiled.origins, 0..) |id, i| {
        if (table.locate(id) != null) continue;
        std.debug.print("insn {d} ({s}) has no origin\n", .{ i, @tagName(compiled.insns[i]) });
        return error.MissingOrigin;
    }
}

test "a lowered call reports the position of the call it came from" {
    const allocator = std.testing.allocator;
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ x = 1
        \\ x + 22
    );
    defer cfg.deinit();

    const compiled = try compile(allocator, cfg);
    defer compiled.deinit(allocator);

    const table = cfg.origins.?;
    var found = false;
    for (compiled.insns, compiled.origins) |insn, id| {
        const call = switch (insn) {
            .call => |c| c,
            else => continue,
        };
        if (!std.mem.eql(u8, call.name, "+")) continue;
        found = true;
        const loc = table.locate(id).?;
        try std.testing.expectEqual(2, loc.pos.line);
        try std.testing.expectEqualStrings("x + 22", table.snippet(id));
    }
    try std.testing.expect(found);
}

test "a spill and its reload inherit the origin of the instruction they serve" {
    const allocator = std.testing.allocator;
    const cfg = try function_mod.compileScope(allocator, "test",
        \\ a = 1
        \\ b = 2
        \\ c = 3
        \\ a + b + c
    );
    defer cfg.deinit();

    const compiled = try compileWithRegs(allocator, cfg, 2);
    defer compiled.deinit(allocator);

    var spills: usize = 0;
    for (compiled.insns, compiled.origins, 0..) |insn, id, i| {
        switch (insn) {
            .strslot, .ldrslot => spills += 1,
            else => continue,
        }
        var matched = false;
        var back = i;
        while (back > 0) {
            back -= 1;
            if (isSpill(compiled.insns[back])) continue;
            matched = compiled.origins[back] == id;
            break;
        }
        var fwd = i + 1;
        while (!matched and fwd < compiled.insns.len) : (fwd += 1) {
            if (isSpill(compiled.insns[fwd])) continue;
            matched = compiled.origins[fwd] == id;
            break;
        }
        try std.testing.expect(matched);
    }
    try std.testing.expect(spills > 0);
}

fn isSpill(insn: LirInsn) bool {
    return switch (insn) {
        .strslot, .ldrslot, .mov => true,
        else => false,
    };
}

fn symOp(read_list: []const Operand, write: ?Operand) SymbolicIr {
    var op: Op = .{ .write = write };
    for (read_list) |operand| {
        op.reads[op.read_len] = operand;
        op.read_len += 1;
    }
    return .{ .op = op };
}

fn expectCheck(
    insns: []const LirInsn,
    symbols: []const SymbolicIr,
    slots: Slot,
    expected: ?anyerror,
) !void {
    const allocator = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    const values = 32;

    var ck = try Checker.init(a, insns, symbols, &.{}, .{
        .classes = try UnionFind(ir.InstructionId).init(a, values),
    }, slots, 0);
    if (expected) |e| {
        ck.blame = false;
        return std.testing.expectError(e, ck.run(a));
    }
    return ck.run(a);
}

test "the checker follows a value through a move and through a slot" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .mov = .{ .dst = 3, .src = 1 } },
        .{ .strslot = .{ .slot = 0, .src = 3 } },
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qtrue } } },
        .{ .ldrimm = .{ .dst = 3, .val = .{ .imm = .qtrue } } },
        .{ .ldrslot = .{ .dst = 2, .slot = 0 } },
        .{ .leave = .{ .src = 2 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        .move,
        .spill,
        symOp(&.{}, .{ .reg = 1, .orig = 9 }),
        symOp(&.{}, .{ .reg = 3, .orig = 9 }),
        .reload,
        symOp(&.{.{ .reg = 2, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 1, null);
}

test "the checker rejects a read of a register holding the wrong value" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .ldrimm = .{ .dst = 2, .val = .{ .imm = .qtrue } } },
        .{ .mov = .{ .dst = 3, .src = 2 } },
        .{ .leave = .{ .src = 3 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        symOp(&.{}, .{ .reg = 2, .orig = 9 }),
        .move,
        symOp(&.{.{ .reg = 3, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.ReadWrongValue);
}

test "the checker rejects a read of a register nothing wrote" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .leave = .{ .src = 3 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        symOp(&.{.{ .reg = 3, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.ReadUnestablished);
}

test "the checker rejects a read of a register two paths disagree about" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 0, .val = .{ .imm = .qtrue } } },
        .{ .brif = .{ .cond = 0, .truthy = 2, .falsy = 4 } },
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qnil } } },
        .{ .jump = .{ .target = 6 } },
        .{ .ldrimm = .{ .dst = 1, .val = .{ .imm = .qtrue } } },
        .{ .jump = .{ .target = 6 } },
        .{ .leave = .{ .src = 1 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 0, .orig = 1 }),
        symOp(&.{.{ .reg = 0, .orig = 1 }}, null),
        symOp(&.{}, .{ .reg = 1, .orig = 7 }),
        symOp(&.{}, null),
        symOp(&.{}, .{ .reg = 1, .orig = 9 }),
        symOp(&.{}, null),
        symOp(&.{.{ .reg = 1, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.ReadConflicted);
}

test "the checker rejects a survivor a call site forgot to save" {
    const saved = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qnil } } },
        .{ .pushregs = .{ .mask = 1 << 5 } },
        .{ .call = .{ .name = "f", .argc = 1, .saved = 1 << 5 } },
        .{ .leave = .{ .src = 5 } },
    };
    const saved_symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 5, .orig = 7 }),
        .spill,
        symOp(&.{}, .{ .reg = ret, .orig = 9 }),
        symOp(&.{.{ .reg = 5, .orig = 7 }}, null),
    };
    try expectCheck(&saved, &saved_symbols, 0, null);

    const lost = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qnil } } },
        .{ .call = .{ .name = "f", .argc = 1 } },
        .{ .leave = .{ .src = 5 } },
    };
    const lost_symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 5, .orig = 7 }),
        symOp(&.{}, .{ .reg = ret, .orig = 9 }),
        symOp(&.{.{ .reg = 5, .orig = 7 }}, null),
    };
    try expectCheck(&lost, &lost_symbols, 0, error.ReadUnestablished);
}

test "the checker sees a call move its result to ret_scratch before restoring ret" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = ret, .val = .{ .imm = .qnil } } },
        .{ .pushregs = .{ .mask = 1 << ret } },
        .{ .call = .{ .name = "f", .argc = 1, .saved = 1 << ret } },
        .{ .mov = .{ .dst = 1, .src = ret_scratch } },
        .{ .leave = .{ .src = 1 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = ret, .orig = 7 }),
        .spill,
        symOp(&.{}, .{ .reg = ret, .orig = 9 }),
        .move,
        symOp(&.{.{ .reg = 1, .orig = 9 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, null);

    var wrong = insns;
    wrong[3] = .{ .mov = .{ .dst = 1, .src = ret } };
    try expectCheck(&wrong, &symbols, 0, error.ReadWrongValue);
}

test "the checker rejects a survivor run that outlives its block" {
    const insns = [_]LirInsn{
        .{ .ldrimm = .{ .dst = 5, .val = .{ .imm = .qnil } } },
        .{ .pushregs = .{ .mask = 1 << 5 } },
        .{ .jump = .{ .target = 3 } },
        .{ .leave = .{ .src = 5 } },
    };
    const symbols = [_]SymbolicIr{
        symOp(&.{}, .{ .reg = 5, .orig = 7 }),
        .spill,
        symOp(&.{}, null),
        symOp(&.{.{ .reg = 5, .orig = 7 }}, null),
    };
    try expectCheck(&insns, &symbols, 0, error.StackSpansBlocks);
}

test "VLirFunction numbers blocks by 2 and reports virtual and fixed operands" {
    const mem = std.testing.allocator;
    const blocks = try mem.alloc(LirBlock, 2);
    blocks[0] = .{ .id = 0, .entry = true };
    blocks[1] = .{ .id = 1 };

    var func: VLirFunction = .{ .blocks = blocks };
    defer func.deinit(mem);
    try func.blocks[0].succs.append(mem, 1);
    try func.blocks[1].preds.append(mem, 0);

    const v0 = func.newVReg();
    const v1 = func.newVReg();
    const v2 = func.newVReg();

    try func.blocks[0].insns.append(mem, .{ .ldrimm = .{ .dst = v0, .val = .{ .imm = .qnil } } });
    try func.blocks[0].insns.append(mem, .{ .mov = .{ .dst = Location.fromReg(arg(0)), .src = v0 } });
    try func.blocks[0].insns.append(mem, .{ .call = .{ .name = "foo", .argc = 1 } });
    try func.blocks[0].insns.append(mem, .{ .mov = .{ .dst = v1, .src = Location.fromReg(ret) } });
    try func.blocks[0].insns.append(mem, .{ .add = .{ .dst = v2, .lhs = v0, .rhs = v1 } });

    const total = func.numberInsns();
    // Block 0: label at 0, 5 insns at 2, 4, 6, 8, 10 -> [0, 12)
    try std.testing.expectEqual(@as(u64, 0), func.blocks[0].from);
    try std.testing.expectEqual(@as(u64, 12), func.blocks[0].to);
    // Block 1 (empty): label at 12 -> [12, 14)
    try std.testing.expectEqual(@as(u64, 12), func.blocks[1].from);
    try std.testing.expectEqual(@as(u64, 14), func.blocks[1].to);
    try std.testing.expectEqual(@as(u64, 14), total);

    const mov_ops = func.blocks[0].insns.items[1].operands();
    try std.testing.expectEqualSlices(Location, &.{v0}, mov_ops.reads());
    try std.testing.expectEqual(Location.fromReg(arg(0)), mov_ops.write.?);

    const call_ops = func.blocks[0].insns.items[2].operands();
    try std.testing.expectEqualSlices(Location, &.{Location.fromReg(arg(0))}, call_ops.reads());
    try std.testing.expectEqual(Location.fromReg(ret), call_ops.write.?);

    const add_ops = func.blocks[0].insns.items[4].operands();
    try std.testing.expectEqualSlices(Location, &.{ v0, v1 }, add_ops.reads());
    try std.testing.expectEqual(v2, add_ops.write.?);
}

test "lowerToVLir lowers calls with explicit fixed-reg moves and skips dead results" {
    const mem = std.testing.allocator;
    const outer = try function_mod.compileScope(mem, "test",
        \\ def foo a, b
        \\   a.bar b
        \\   a.baz b
        \\ end
    );
    defer outer.deinit();
    const cfg = outer.children[0];
    try cfg.dropGuards();
    try cfg.duplicateReturns();

    var vlir = try VLirFunction.fromHir(mem, cfg);
    defer vlir.deinit(mem);

    try std.testing.expectEqual(@as(usize, 1), vlir.blocks.len);
    const insns = vlir.blocks[0].insns.items;

    // Count calls, arg moves, and return-value moves (only the second call is live).
    var calls: usize = 0;
    var ret_moves: usize = 0;
    var arg_moves: usize = 0;
    for (insns) |insn| {
        switch (insn) {
            .call => calls += 1,
            .mov => |m| {
                if (m.src.eql(Location.fromReg(ret))) ret_moves += 1;
                if (m.dst == .preg) arg_moves += 1;
            },
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), calls);
    try std.testing.expectEqual(@as(usize, 1), ret_moves);
    try std.testing.expectEqual(@as(usize, 4), arg_moves);
    try std.testing.expectEqual(insns.len, vlir.blocks[0].origins.items.len);
}

test "lowerToVLir breaks phi swap cycles with a fresh vreg and wires CFG edges" {
    const mem = std.testing.allocator;
    const outer = try function_mod.compileScope(mem, "test",
        \\ def swap_loop a, b, n
        \\   while n > 0
        \\     a, b = b, a
        \\     n = n - 1
        \\   end
        \\   a
        \\ end
    );
    defer outer.deinit();
    const cfg = outer.children[0];
    try cfg.dropGuards();
    try cfg.duplicateReturns();

    var vlir = try VLirFunction.fromHir(mem, cfg);
    defer vlir.deinit(mem);

    // Every successor edge has a matching predecessor edge, and all blocks have from < to.
    for (vlir.blocks) |b| {
        try std.testing.expect(b.from < b.to);
        try std.testing.expectEqual(b.insns.items.len, b.origins.items.len);
        for (b.succs.items) |s| {
            try std.testing.expect(std.mem.indexOfScalar(u32, vlir.blocks[s].preds.items, b.id) != null);
        }
    }

    // The swap `a, b = b, a` requires a 3-move cycle break using a temp vreg (no preg).
    var vreg_moves: usize = 0;
    for (vlir.blocks) |b| {
        for (b.insns.items) |insn| {
            if (insn == .mov and insn.mov.src == .vreg and insn.mov.dst == .vreg) {
                vreg_moves += 1;
            }
        }
    }
    try std.testing.expect(vreg_moves >= 3);
}

test "lowerToVLir handles overflow params, gather_rest, critical edges, and rescue" {
    const mem = std.testing.allocator;
    const outer = try function_mod.compileScope(mem, "test",
        \\ def many a, b, c, d, e, f, g, h, i
        \\   begin
        \\     x = a ? h : i
        \\   rescue
        \\     x = g
        \\   end
        \\   x
        \\ end
        \\ def resty a, *rest
        \\   [a, rest]
        \\ end
    );
    defer outer.deinit();

    for (outer.children) |cfg| {
        try cfg.dropGuards();
        try cfg.duplicateReturns();

        var vlir = try VLirFunction.fromHir(mem, cfg);
        defer vlir.deinit(mem);

        for (vlir.blocks) |b| {
            try std.testing.expect(b.from < b.to);
            try std.testing.expectEqual(b.insns.items.len, b.origins.items.len);
        }
    }

    // `many` has overflow parameters (`h`, `i`) lowered to `ldrarg` and a catch handler.
    const many = outer.children[0];
    var many_vlir = try VLirFunction.fromHir(mem, many);
    defer many_vlir.deinit(mem);
    var ldrargs: usize = 0;
    var has_catch = false;
    for (many_vlir.blocks) |b| {
        if (b.catch_handler != null) has_catch = true;
        for (b.insns.items) |insn| {
            if (insn == .ldrarg) ldrargs += 1;
        }
    }
    try std.testing.expect(ldrargs >= 2);
    try std.testing.expect(has_catch);

    // `resty` emits `gather_rest` preceded by fixed-reg moves into `arg(first..)`.
    const resty = outer.children[1];
    var resty_vlir = try VLirFunction.fromHir(mem, resty);
    defer resty_vlir.deinit(mem);
    var has_gather = false;
    for (resty_vlir.blocks) |b| {
        for (b.insns.items) |insn| {
            if (insn == .gather_rest) has_gather = true;
        }
    }
    try std.testing.expect(has_gather);
}

test "VLirFunction.buildIntervals records lifetime holes and ascending use positions" {
    const mem = std.testing.allocator;
    const outer = try function_mod.compileScope(mem, "test",
        \\ def loop_hole a, n
        \\   acc = 1
        \\   while n > 0
        \\     acc = acc * n
        \\     n = n - 1
        \\   end
        \\   a + acc
        \\ end
    );
    defer outer.deinit();
    const cfg = outer.children[0];
    try cfg.dropGuards();
    try cfg.duplicateReturns();

    var vlir = try VLirFunction.fromHir(mem, cfg);
    defer vlir.deinit(mem);

    var liveness = try vlir.analyze(mem);
    defer liveness.deinit(mem);

    var built = try vlir.buildIntervals(mem, &liveness);
    defer built.deinit(mem);

    // Every interval's ranges and uses must be ascending and disjoint, and at least
    // one loop-carried value (`acc`) must exhibit a lifetime hole across the body tail.
    var saw_hole = false;
    for (built.intervals) |*iv| {
        if (iv.ranges.items.len > 1) saw_hole = true;
        var prev_to: u64 = 0;
        for (iv.ranges.items) |r| {
            try std.testing.expect(r.from < r.to);
            try std.testing.expect(r.from >= prev_to);
            prev_to = r.to;
        }
        var prev_use: u64 = 0;
        for (iv.uses.items) |u| {
            try std.testing.expect(u.pos >= prev_use);
            prev_use = u.pos;
        }
        if (iv.uses.items.len > 0) {
            try std.testing.expectEqual(iv.uses.items[0].pos, iv.firstUse().?);
            try std.testing.expectEqual(
                @as(u64, std.math.maxInt(u64)),
                iv.nextUseAfter(prev_use + 1),
            );
        }
    }
    try std.testing.expect(saw_hole);
}
