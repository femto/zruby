//! `Kernel#sprintf` / `Kernel#format`

const std = @import("std");
const Value = @import("value.zig").Value;
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const RHash = @import("hash.zig").RHash;
const encoding = @import("encoding.zig");
const RMethod = @import("method.zig").RMethod;
const bignum = @import("bignum.zig");
const RBignum = bignum.RBignum;
const numeric = @import("numeric.zig");
const object = @import("object.zig");
const handle = @import("handle.zig");

const Flags = struct {
    minus: bool = false, // `-` left-justify
    zero: bool = false, // `0` pad with zeros
    plus: bool = false, // `+` always show a sign
    space: bool = false, // ` ` leading space on non-negative
    hash: bool = false, // `#` alternate form (0x / 0 / 0b prefix)
};

const Out = std.ArrayList(u8);

pub fn initialize(rt: *Runtime) !void {
    const scope = rt.newScope();
    defer scope.release();
    try rt.definePrivateFrozenMethod(rt.mKernel, "sprintf", kernelSprintf);
    const id_sprintf = try rt.intern("sprintf");
    const id_format = try rt.intern("format");
    try rt.aliasMethod(rt.mKernel, id_format, id_sprintf);
    const sclass = scope.holdRef(try rt.singletonClassOf(rt.mKernel));
    const entry = rt.findInstanceMethod(rt.mKernel, id_sprintf).?;
    try rt.defineEntry(sclass.get(), id_sprintf, .{ .existing = .{ .def = entry.cast(RMethod).def, .lock = .frozen } }, .public);
    try rt.aliasMethod(sclass.get(), id_format, id_sprintf);
}

pub const ArgList = union(enum) {
    array: handle.Ref,
    single: handle.Ref,
    slice: []const Value,

    fn len(self: ArgList) usize {
        return switch (self) {
            .array => |h| h.get().cast(RArray).slice().len,
            .single => 1,
            .slice => |s| s.len,
        };
    }

    fn at(self: ArgList, idx: usize) Value {
        return switch (self) {
            .array => |h| h.get().cast(RArray).slice()[idx],
            .single => |h| h.get(),
            .slice => |s| s[idx],
        };
    }
};

const ArgMode = enum { none, unnumbered, numbered, named };

fn kernelSprintf(rt: *Runtime, _: Value, args: []const Value) Error!Value {
    if (args.len == 0) return rt.raiseWith(rt.eArgumentError, "no format string given");
    const scope = rt.newScope();
    defer scope.release();
    const fmt_h = scope.holdRef(try encoding.REncoding.coerceToStr(rt, args[0]));
    return formatArgs(rt, fmt_h.get(), .{ .slice = args[1..] });
}

/// Format `fmt_val` against `args`, returning a new `String`.
pub fn formatArgs(rt: *Runtime, fmt_val: Value, args: ArgList) Error!Value {
    const scope = rt.newScope();
    defer scope.release();

    const fmt_enc = fmt_val.encodingIndex();
    const fmt = try rt.mem.dupe(u8, fmt_val.cast(RString).slice());
    defer rt.mem.free(fmt);

    var out: Out = .empty;
    defer out.deinit(rt.mem);

    var res_enc: encoding.Enc = fmt_enc;
    var res_ascii: bool = true;
    var mode: ArgMode = .none;
    var argi: usize = 0;
    var hash_h: ?handle.Ref = null;

    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%') {
            const start = i;
            while (i < fmt.len and fmt[i] != '%') : (i += 1) {}
            const lit = fmt[start..i];
            if (res_ascii and encoding.coderange.searchNonAscii(lit) != null) res_ascii = false;
            try out.appendSlice(rt.mem, lit);
            continue;
        }
        i += 1; // consume '%'
        if (i >= fmt.len) {
            return rt.raiseWith(rt.eArgumentError, "incomplete format specifier; use %% (double %) instead");
        }

        var flags: Flags = .{};
        var width: ?usize = null;
        var has_width = false;
        var prec: ?usize = null;
        var has_prec = false;
        var pos_arg: ?usize = null;
        var name_ref: ?[]const u8 = null;
        var brace_name: ?[]const u8 = null;

        while (i < fmt.len) {
            switch (fmt[i]) {
                ' ' => {
                    flags.space = true;
                    i += 1;
                },
                '#' => {
                    flags.hash = true;
                    i += 1;
                },
                '+' => {
                    flags.plus = true;
                    i += 1;
                },
                '-' => {
                    flags.minus = true;
                    i += 1;
                },
                '0' => {
                    var j = i;
                    while (j < fmt.len and fmt[j] == '0') : (j += 1) {}
                    if (j < fmt.len and fmt[j] == '$') {
                        return rt.raiseWith(rt.eArgumentError, "invalid positional argument 0");
                    }
                    flags.zero = true;
                    i += 1;
                },
                '1'...'9' => {
                    const n = parseDecimal32(fmt, &i) catch return rt.raiseWith(rt.eArgumentError, "width too big");
                    if (i < fmt.len and fmt[i] == '$') {
                        i += 1;
                        if (pos_arg != null or name_ref != null) {
                            return rt.raiseWith(rt.eArgumentError, "value given twice");
                        }
                        if (mode == .unnumbered or mode == .named) {
                            return rt.raiseWith(rt.eArgumentError, "numbered argument mixed with unnumbered");
                        }
                        mode = .numbered;
                        pos_arg = n;
                    } else {
                        if (has_width) return rt.raiseWith(rt.eArgumentError, "width given twice");
                        width = n;
                        has_width = true;
                    }
                },
                '*' => {
                    i += 1;
                    if (has_width) return rt.raiseWith(rt.eArgumentError, "width given twice");
                    const w = try parseStarArg(rt, fmt, &i, args, &argi, &mode);
                    if (w < 0) {
                        if (w == std.math.minInt(i64) or -w > std.math.maxInt(i32)) {
                            return rt.raiseWith(rt.eArgumentError, "width too big");
                        }
                        flags.minus = true;
                        width = @intCast(-w);
                    } else {
                        if (w > std.math.maxInt(i32)) return rt.raiseWith(rt.eArgumentError, "width too big");
                        width = @intCast(w);
                    }
                    has_width = true;
                },
                '.' => {
                    i += 1;
                    if (has_prec) return rt.raiseWith(rt.eArgumentError, "precision given twice");
                    has_prec = true;
                    if (i < fmt.len and fmt[i] == '*') {
                        i += 1;
                        const p = try parseStarArg(rt, fmt, &i, args, &argi, &mode);
                        if (p >= 0) {
                            if (p > std.math.maxInt(i32)) return rt.raiseWith(rt.eArgumentError, "precision too big");
                            prec = @intCast(p);
                        }
                    } else if (i < fmt.len and fmt[i] >= '0' and fmt[i] <= '9') {
                        prec = parseDecimal32(fmt, &i) catch return rt.raiseWith(rt.eArgumentError, "precision too big");
                    } else {
                        prec = 0;
                    }
                },
                '<' => {
                    if (name_ref != null or pos_arg != null) {
                        return rt.raiseWith(rt.eArgumentError, "name given twice");
                    }
                    const close = std.mem.indexOfScalarPos(u8, fmt, i + 1, '>') orelse
                        return rt.raiseWith(rt.eArgumentError, "malformed name - unmatched parenthesis");
                    name_ref = fmt[i + 1 .. close];
                    i = close + 1;
                    if (mode == .unnumbered or mode == .numbered) {
                        return rt.raiseWith(rt.eArgumentError, "named argument mixed with unnamed");
                    }
                    mode = .named;
                },
                '{' => {
                    if (name_ref != null or pos_arg != null) {
                        return rt.raiseWith(rt.eArgumentError, "name given twice");
                    }
                    const close = std.mem.indexOfScalarPos(u8, fmt, i + 1, '}') orelse
                        return rt.raiseWith(rt.eArgumentError, "malformed name - unmatched parenthesis");
                    brace_name = fmt[i + 1 .. close];
                    i = close + 1;
                    if (mode == .unnumbered or mode == .numbered) {
                        return rt.raiseWith(rt.eArgumentError, "named argument mixed with unnamed");
                    }
                    mode = .named;
                    break;
                },
                else => break,
            }
        }

        if (brace_name) |bname| {
            const val = try lookupHash(rt, scope, &hash_h, args, bname, fmt_enc, '{', '}');
            try appendStr(rt, &out, val, flags, width, prec, &res_enc, &res_ascii);
            continue;
        }

        if (i >= fmt.len) return rt.raiseWith(rt.eArgumentError, "malformed format string");
        const conv = fmt[i];
        i += 1;

        if (conv == '%') {
            if (pos_arg != null or name_ref != null) {
                return rt.raiseWith(rt.eArgumentError, "malformed format string - %%");
            }
            try out.append(rt.mem, '%');
            continue;
        }

        switch (conv) {
            'd', 'i', 'u', 'x', 'X', 'o', 'b', 'B', 's', 'p', 'c', 'f', 'e', 'E', 'g', 'G', 'a', 'A' => {},
            else => return rt.raisef(rt.eArgumentError, "malformed format string - %%{c}", .{conv}),
        }

        const val = try resolveValue(rt, scope, &hash_h, args, &argi, &mode, pos_arg, name_ref, fmt_enc);
        switch (conv) {
            'd', 'i', 'u' => try appendInt(rt, &out, try toIntValue(rt, val), 10, .lower, flags, width, prec),
            'x' => try appendInt(rt, &out, try toIntValue(rt, val), 16, .lower, flags, width, prec),
            'X' => try appendInt(rt, &out, try toIntValue(rt, val), 16, .upper, flags, width, prec),
            'o' => try appendInt(rt, &out, try toIntValue(rt, val), 8, .lower, flags, width, prec),
            'b' => try appendInt(rt, &out, try toIntValue(rt, val), 2, .lower, flags, width, prec),
            'B' => try appendInt(rt, &out, try toIntValue(rt, val), 2, .upper, flags, width, prec),
            's' => try appendStr(rt, &out, val, flags, width, prec, &res_enc, &res_ascii),
            'p' => {
                const inspected = try rt.callRuby(val, "inspect", &.{});
                try appendStr(rt, &out, inspected, flags, width, prec, &res_enc, &res_ascii);
            },
            'c' => try appendChar(rt, &out, val, flags, width, &res_enc, &res_ascii),
            'f', 'e', 'E', 'g', 'G' => try appendFloat(rt, &out, val, conv, flags, width, prec),
            'a', 'A' => try appendHexFloat(rt, &out, val, conv == 'A', flags, width, prec),
            else => unreachable,
        }
    }

    if (mode != .numbered and mode != .named and argi < args.len()) {
        if (!(argi == 0 and args.len() == 1 and args.at(0).isHash())) {
            const v_id = try rt.intern("$VERBOSE");
            if (rt.globalGet(v_id) == Value.qtrue) {
                try rt.warn(null, null, "too many arguments for format string");
            }
        }
    }

    return rt.newStringIn(out.items, res_enc);
}

// ---- directive parsing ----

fn parseDecimal32(fmt: []const u8, i: *usize) error{Overflow}!usize {
    var n: u64 = 0;
    while (i.* < fmt.len and fmt[i.*] >= '0' and fmt[i.*] <= '9') : (i.* += 1) {
        n = n * 10 + (fmt[i.*] - '0');
        if (n > std.math.maxInt(i32)) return error.Overflow;
    }
    return @intCast(n);
}

fn parseStarArg(rt: *Runtime, fmt: []const u8, i: *usize, args: ArgList, argi: *usize, mode: *ArgMode) Error!i64 {
    var j = i.*;
    while (j < fmt.len and fmt[j] >= '0' and fmt[j] <= '9') : (j += 1) {}
    const val = if (j > i.* and j < fmt.len and fmt[j] == '$') blk: {
        const n = parseDecimal32(fmt, i) catch return rt.raiseWith(rt.eArgumentError, "argument number too big");
        i.* += 1;
        if (n == 0) return rt.raiseWith(rt.eArgumentError, "invalid positional argument 0");
        if (mode.* == .unnumbered or mode.* == .named) {
            return rt.raiseWith(rt.eArgumentError, "numbered argument mixed with unnumbered");
        }
        mode.* = .numbered;
        break :blk try getNumberedArg(rt, args, n);
    } else blk: {
        if (mode.* == .numbered or mode.* == .named) {
            return rt.raiseWith(rt.eArgumentError, "unnumbered argument mixed with numbered");
        }
        mode.* = .unnumbered;
        break :blk try getUnnumberedArg(rt, args, argi);
    };
    return numeric.RNumeric.toLong(rt, val);
}

// ---- argument access ----

fn getUnnumberedArg(rt: *Runtime, args: ArgList, argi: *usize) Error!Value {
    if (argi.* >= args.len()) return rt.raiseWith(rt.eArgumentError, "too few arguments");
    defer argi.* += 1;
    return args.at(argi.*);
}

fn getNumberedArg(rt: *Runtime, args: ArgList, pos1: usize) Error!Value {
    if (pos1 == 0 or pos1 > args.len()) return rt.raiseWith(rt.eArgumentError, "too few arguments");
    return args.at(pos1 - 1);
}

fn resolveValue(
    rt: *Runtime,
    scope: handle.Scope,
    hash_h: *?handle.Ref,
    args: ArgList,
    argi: *usize,
    mode: *ArgMode,
    pos_arg: ?usize,
    name_ref: ?[]const u8,
    fmt_enc: encoding.Enc,
) Error!Value {
    if (name_ref) |name| {
        return lookupHash(rt, scope, hash_h, args, name, fmt_enc, '<', '>');
    }
    if (pos_arg) |pos| {
        return getNumberedArg(rt, args, pos);
    }
    if (mode.* == .numbered or mode.* == .named) {
        return rt.raiseWith(rt.eArgumentError, "unnumbered argument mixed with numbered");
    }
    mode.* = .unnumbered;
    return getUnnumberedArg(rt, args, argi);
}

fn lookupHash(
    rt: *Runtime,
    scope: handle.Scope,
    hash_h: *?handle.Ref,
    args: ArgList,
    name: []const u8,
    fmt_enc: encoding.Enc,
    open: u8,
    close: u8,
) Error!Value {
    if (hash_h.* == null) {
        if (args.len() != 1) return rt.raiseWith(rt.eArgumentError, "one hash required");
        const h = try encoding.REncoding.isHashLike(rt, args.at(0)) orelse
            return rt.raiseWith(rt.eArgumentError, "one hash required");
        hash_h.* = scope.holdRef(h);
    }
    const h = hash_h.*.?;
    const key_scope = rt.newScope();
    defer key_scope.release();
    const key_sym = key_scope.holdRef(try rt.internDynamicValueWithEncoding(name, fmt_enc));
    if (try h.get().cast(RHash).get(rt, key_sym.get())) |val| return val;
    const default_val = try RHash.aref(rt, h.get(), key_sym.get());
    if (!default_val.isNil()) return default_val;
    return raiseKeyError(rt, h.get(), key_sym.get(), open, name, close);
}

fn raiseKeyError(rt: *Runtime, hash_val: Value, key_sym_arg: Value, open: u8, name: []const u8, close: u8) Error {
    const scope = rt.newScope();
    defer scope.release();
    const hash_h = scope.holdRef(hash_val);
    const key_sym_h = scope.holdRef(key_sym_arg);
    const id_key_err = try rt.intern("KeyError");
    const cls = scope.holdRef(rt.constGet(id_key_err) orelse rt.eIndexError);
    const msg_bytes = try std.fmt.allocPrint(rt.mem, "key{c}{s}{c} not found", .{ open, name, close });
    defer rt.mem.free(msg_bytes);
    const msg = scope.holdRef(try rt.newString(msg_bytes));
    const exc = scope.holdRef(try @import("exception.zig").RException.init(rt, cls.get(), msg.get()));
    const id_recv = try rt.intern("@receiver");
    try exc.get().writeIvar(rt, id_recv, hash_h.get());
    const id_key = try rt.intern("@key");
    try exc.get().writeIvar(rt, id_key, key_sym_h.get());
    return rt.raiseException(exc.get());
}

/// An integer directive's argument, through `Integer()` as in CRuby, which also
/// truncates a Float or Rational and parses a String.
fn toIntValue(rt: *Runtime, v: Value) Error!Value {
    if (v.isInteger()) return v;
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);
    if (held.get().isFloat()) {
        const d = held.get().floatValue();
        if (!std.math.isNan(d) and !std.math.isInf(d)) return bignum.fromF64(rt, d);
    }
    const id_integer = try rt.intern("Integer");
    return rt.dispatch(id_integer, rt.mKernel, &.{held.get()});
}

// ---- conversions ----

fn appendInt(
    rt: *Runtime,
    out: *Out,
    value: Value,
    base: u8,
    case: std.fmt.Case,
    flags: Flags,
    width: ?usize,
    prec: ?usize,
) Error!void {
    var digbuf: [66]u8 = undefined;
    var bigbuf: Out = .empty;
    defer bigbuf.deinit(rt.mem);

    // Sign and magnitude, whichever kind of Integer this is.
    const neg, const digits = if (value.isBignum()) blk: {
        try bignum.appendMagnitude(rt.mem, &bigbuf, value, base, case);
        break :blk .{ value.cast(RBignum).isNegative(), bigbuf.items };
    } else blk: {
        const n = value.toInt();
        const mag: u64 = @abs(n);
        break :blk .{ n < 0, digbuf[0..std.fmt.printInt(&digbuf, mag, base, case, .{})] };
    };
    const is_zero = digits.len == 1 and digits[0] == '0';
    if (neg and base != 10 and !flags.plus and !flags.space) {
        return appendComplement(rt, out, digits, base, case, flags, width, prec);
    }

    const eff_digits = if (is_zero and prec != null and prec.? == 0 and !(flags.hash and base == 8)) "" else digits;

    // Precision on an integer is the minimum digit count (zero-extended).
    const prec_zeros = if (prec) |p| (if (eff_digits.len < p) p - eff_digits.len else 0) else 0;

    const sign: []const u8 = if (neg) "-" else if (flags.plus) "+" else if (flags.space) " " else "";
    const prefix: []const u8 = if (flags.hash and !is_zero) switch (base) {
        16 => if (case == .upper) "0X" else "0x",
        8 => if (prec_zeros == 0) "0" else "",
        2 => if (case == .upper) "0B" else "0b",
        else => "",
    } else "";

    const body_len = sign.len + prefix.len + prec_zeros + eff_digits.len;
    const pad = if (width) |w| (if (w > body_len) w - body_len else 0) else 0;

    // The `0` flag is ignored when left-justifying or when a precision is given.
    const zero_pad = flags.zero and !flags.minus and prec == null;

    if (flags.minus) {
        try out.appendSlice(rt.mem, sign);
        try out.appendSlice(rt.mem, prefix);
        try out.appendNTimes(rt.mem, '0', prec_zeros);
        try out.appendSlice(rt.mem, eff_digits);
        try out.appendNTimes(rt.mem, ' ', pad);
    } else if (zero_pad) {
        try out.appendSlice(rt.mem, sign);
        try out.appendSlice(rt.mem, prefix);
        try out.appendNTimes(rt.mem, '0', pad + prec_zeros);
        try out.appendSlice(rt.mem, eff_digits);
    } else {
        try out.appendNTimes(rt.mem, ' ', pad);
        try out.appendSlice(rt.mem, sign);
        try out.appendSlice(rt.mem, prefix);
        try out.appendNTimes(rt.mem, '0', prec_zeros);
        try out.appendSlice(rt.mem, eff_digits);
    }
}

/// `%f`, `%e`/`%E` and `%g`/`%G`, handed to libc's `snprintf` with the directive
/// rebuilt from what the parser read.
///
/// Not `std.fmt.float`, which is Ryu: it renders from the *shortest* decimal that
/// round-trips, so it cannot expand a value past those digits (`%.20f` of `0.1` is
/// `0.10000000000000000555`, not zeros) and it breaks ties away from zero where C
/// and Ruby go to even (`%.2f` of `0.125` is `0.12`). Both need the exact binary
/// value in arbitrary-precision decimal — a dtoa, which is the one piece of the C
/// stack worth borrowing rather than rewriting. The integer and string directives
/// above stay in Zig, where nothing is lost.
/// A negative `%x`, `%o` or `%b` without a sign, given its magnitude's digits:
/// `..` and its two's complement, the shortest digits that start with the top
/// digit (`..f01` for -255), as CRuby prints it. Width and precision count the
/// dots, and padding repeats the top digit.
fn appendComplement(rt: *Runtime, out: *Out, mag: []const u8, base: u8, case: std.fmt.Case, flags: Flags, width: ?usize, prec: ?usize) Error!void {
    // k digits hold base^k - mag with the top digit leading once base^(k-1) >= mag.
    const power = mag[0] == '1' and std.mem.allEqual(u8, mag[1..], '0');
    const k = if (power) mag.len else mag.len + 1;
    const digits = try rt.mem.alloc(u8, k);
    defer rt.mem.free(digits);
    // base^k - mag is (base^k - 1 - mag) + 1: complement every digit, then add one.
    for (digits, 0..) |*d, i| {
        const m = if (i < k - mag.len) 0 else std.fmt.charToDigit(mag[i - (k - mag.len)], base) catch unreachable;
        d.* = base - 1 - m;
    }
    var i = k;
    while (i > 0) {
        i -= 1;
        if (digits[i] < base - 1) {
            digits[i] += 1;
            break;
        }
        digits[i] = 0;
    }
    for (digits) |*d| d.* = std.fmt.digitToChar(d.*, case);
    const top = std.fmt.digitToChar(base - 1, case);

    const prefix: []const u8 = if (flags.hash) switch (base) {
        16 => if (case == .upper) "0X" else "0x",
        2 => if (case == .upper) "0B" else "0b",
        else => "",
    } else "";
    const fill = if (prec) |p|
        (p -| 2) -| k
    else if (flags.zero and !flags.minus)
        ((width orelse 0) -| (prefix.len + 2)) -| k
    else
        0;
    const spaces = (width orelse 0) -| (prefix.len + 2 + fill + k);

    if (!flags.minus) try out.appendNTimes(rt.mem, ' ', spaces);
    try out.appendSlice(rt.mem, prefix);
    try out.appendSlice(rt.mem, "..");
    try out.appendNTimes(rt.mem, top, fill);
    try out.appendSlice(rt.mem, digits);
    if (flags.minus) try out.appendNTimes(rt.mem, ' ', spaces);
}

fn appendFloat(
    rt: *Runtime,
    out: *Out,
    v: Value,
    conv: u8,
    flags: Flags,
    width: ?usize,
    prec: ?usize,
) Error!void {
    const d = try floatArg(rt, v);

    if (!std.math.isFinite(d)) {
        // C spells these inf and nan, uppercased by %E and %G, and pads them
        // with zeros; CRuby prints Inf and NaN, padded with spaces, and never
        // signs a NaN negative.
        const nan = std.math.isNan(d);
        const sign: []const u8 = if (!nan and d < 0) "-" else if (flags.plus) "+" else if (flags.space) " " else "";
        const pad = (width orelse 0) -| (sign.len + 3);
        if (!flags.minus) try out.appendNTimes(rt.mem, ' ', pad);
        try out.appendSlice(rt.mem, sign);
        try out.appendSlice(rt.mem, if (nan) "NaN" else "Inf");
        if (flags.minus) try out.appendNTimes(rt.mem, ' ', pad);
        return;
    }

    var spec: [40]u8 = undefined;
    const fmt = buildSpec(&spec, conv, flags, width, prec);

    // `snprintf` answers the length it wanted, so the first call sizes and the
    // second writes. The stack buffer covers every ordinary directive; only a wide
    // `%NNNf` or a large precision reaches the allocation.
    var stackbuf: [256]u8 = undefined;
    const want = snprintf(&stackbuf, stackbuf.len, fmt, d);
    if (want < 0) return rt.raiseWith(rt.eArgumentError, "malformed format string");

    const len: usize = @intCast(want);
    if (len < stackbuf.len) return out.appendSlice(rt.mem, stackbuf[0..len]);

    const heap = try rt.mem.alloc(u8, len + 1);
    defer rt.mem.free(heap);
    _ = snprintf(heap.ptr, heap.len, fmt, d);
    try out.appendSlice(rt.mem, heap[0..len]);
}

/// `%a`, written out here rather than by `snprintf`: CRuby formats it with its
/// own BSD printf, which normalizes subnormals (`0x1p-1074`) and carries a
/// rounded-up leading digit into the exponent (`%.0a` of 1.5 is `0x1p+1`),
/// where glibc does neither.
fn appendHexFloat(rt: *Runtime, out: *Out, v: Value, upper: bool, flags: Flags, width: ?usize, prec: ?usize) Error!void {
    const d = try floatArg(rt, v);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const sign: []const u8 = if (std.math.signbit(d) and !std.math.isNan(d)) "-" else if (flags.plus) "+" else if (flags.space) " " else "";

    if (!std.math.isFinite(d)) {
        w.writeAll(if (std.math.isNan(d)) "NaN" else "Inf") catch unreachable;
        return padded(rt, out, sign, "", w.buffered(), flags.minus, false, width);
    }

    // The value as lead.frac * 2**exp with lead 1, or 0 for zero; frac is 52 bits.
    const bits: u64 = @bitCast(d);
    const biased: i32 = @intCast((bits >> 52) & 0x7ff);
    var frac: u64 = bits & ((1 << 52) - 1);
    var lead: u64 = 1;
    var exp: i32 = biased - 1023;
    if (biased == 0) {
        if (frac == 0) {
            lead = 0;
            exp = 0;
        } else {
            // Subnormal: shift the leading one up into the lead digit.
            const shift: u6 = @intCast(@clz(frac) - 11);
            frac = (frac << shift) & ((1 << 52) - 1);
            exp = -1022 - @as(i32, shift);
        }
    }

    var ndigits: usize = 13;
    if (prec) |p| if (p < 13) {
        // Round off the dropped hex digits, half to even, carrying into lead.
        const drop: u6 = @intCast((13 - p) * 4);
        const rest = frac & ((@as(u64, 1) << drop) - 1);
        const half = @as(u64, 1) << (drop - 1);
        frac >>= drop;
        const odd = (if (p == 0) lead else frac) & 1 == 1;
        if (rest > half or (rest == half and odd)) {
            frac += 1;
            if (frac >> @intCast(p * 4) != 0) {
                frac = 0;
                exp += 1;
            }
        }
        ndigits = p;
    };

    var digits_buf: [13]u8 = undefined;
    const digits = digits_buf[0..ndigits];
    for (digits, 0..) |*ch, i| ch.* = "0123456789abcdef"[@intCast((frac >> @intCast((ndigits - 1 - i) * 4)) & 0xf)];
    var shown = digits.len;
    if (prec == null) while (shown > 0 and digits[shown - 1] == '0') : (shown -= 1) {};

    w.print("{d}", .{lead}) catch unreachable;
    if (shown > 0 or (prec orelse 0) > 0 or flags.hash) w.writeByte('.') catch unreachable;
    w.writeAll(digits[0..shown]) catch unreachable;
    var tail: [16]u8 = undefined;
    const exp_text = std.fmt.bufPrint(&tail, "p{c}{d}", .{ @as(u8, if (exp < 0) '-' else '+'), @abs(exp) }) catch unreachable;

    // Precision past the 13 digits a double has is zeros.
    const extra = if (prec) |p| p -| 13 else 0;
    const partial_len, const overflow1 = @addWithOverflow(w.buffered().len, extra);
    const body_len, const overflow2 = @addWithOverflow(partial_len, exp_text.len);
    if (overflow1 != 0 or overflow2 != 0) return rt.raiseWith(rt.eArgumentError, "format precision is too large");
    const body = try rt.mem.alloc(u8, body_len);
    defer rt.mem.free(body);
    @memcpy(body[0..w.buffered().len], w.buffered());
    @memset(body[w.buffered().len..][0..extra], '0');
    @memcpy(body[w.buffered().len + extra ..], exp_text);
    if (upper) for (body) |*ch| {
        ch.* = std.ascii.toUpper(ch.*);
    };
    try padded(rt, out, sign, if (upper) "0X" else "0x", body, flags.minus, flags.zero, width);
}

/// `sign ++ prefix ++ body` padded to `width`: spaces on the left, or on the
/// right with `-`, or zeros between the prefix and the body with `0`.
fn padded(rt: *Runtime, out: *Out, sign: []const u8, prefix: []const u8, body: []const u8, minus: bool, zero: bool, width: ?usize) Error!void {
    const len = sign.len + prefix.len + body.len;
    const fill = (width orelse 0) -| len;
    if (!minus and !zero) try out.appendNTimes(rt.mem, ' ', fill);
    try out.appendSlice(rt.mem, sign);
    try out.appendSlice(rt.mem, prefix);
    if (!minus and zero) try out.appendNTimes(rt.mem, '0', fill);
    try out.appendSlice(rt.mem, body);
    if (minus) try out.appendNTimes(rt.mem, ' ', fill);
}

extern "c" fn snprintf(noalias buf: ?[*]u8, size: usize, noalias fmt: [*:0]const u8, ...) c_int;

/// Rebuild the directive as C spells it, from the pieces the parser read. Every
/// flag, the width and the precision mean the same thing to `snprintf`, so this is
/// a transcription and not a translation.
fn buildSpec(buf: []u8, conv: u8, flags: Flags, width: ?usize, prec: ?usize) [*:0]const u8 {
    var n: usize = 0;
    buf[n] = '%';
    n += 1;
    for ([_]struct { on: bool, ch: u8 }{
        .{ .on = flags.minus, .ch = '-' },
        .{ .on = flags.plus, .ch = '+' },
        .{ .on = flags.space, .ch = ' ' },
        .{ .on = flags.zero, .ch = '0' },
        .{ .on = flags.hash, .ch = '#' },
    }) |f| {
        if (f.on) {
            buf[n] = f.ch;
            n += 1;
        }
    }
    if (width) |w| n += std.fmt.printInt(buf[n..], w, 10, .lower, .{});
    if (prec) |p| {
        buf[n] = '.';
        n += 1;
        n += std.fmt.printInt(buf[n..], p, 10, .lower, .{});
    }
    buf[n] = conv;
    buf[n + 1] = 0;
    return @ptrCast(buf.ptr);
}

/// A `%f` argument as a double, through `Float()` as in CRuby, which takes any
/// numeric and parses a String.
fn floatArg(rt: *Runtime, v: Value) Error!f64 {
    if (v.isFloat()) return v.floatValue();
    if (v.isFixnum()) return @floatFromInt(v.toInt());
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);
    const id_float = try rt.intern("Float");
    return (try rt.dispatch(id_float, rt.mKernel, &.{held.get()})).floatValue();
}

fn mergeEncoding(rt: *Runtime, res_enc: *encoding.Enc, res_ascii: *bool, enc: encoding.Enc, bytes: []const u8) Error!void {
    const arg_ascii = encoding.coderange.searchNonAscii(bytes) == null;
    if (res_enc.* == enc) {
        if (!arg_ascii) res_ascii.* = false;
        return;
    }
    if (arg_ascii) return;
    if (res_ascii.*) {
        res_enc.* = enc;
        res_ascii.* = false;
        return;
    }
    return rt.raisef(rt.eCompatibilityError, "incompatible character encodings: {s} and {s}", .{
        res_enc.inspectName(),
        enc.inspectName(),
    });
}

fn appendStr(
    rt: *Runtime,
    out: *Out,
    v: Value,
    flags: Flags,
    width: ?usize,
    prec: ?usize,
    res_enc: *encoding.Enc,
    res_ascii: *bool,
) Error!void {
    // Nothing below allocates on the heap, so the bytes stay put while they're copied.
    const text = try stringBytes(rt, v);
    var full = text.bytes;
    // Width and precision count characters, so a cut never splits one.
    if (prec) |p| full = full[0..text.chars.offsetOf(full, p)];
    try mergeEncoding(rt, res_enc, res_ascii, text.enc, full);
    const pad = if (width) |w| w -| text.chars.count(full) else 0;
    if (flags.minus) {
        try out.appendSlice(rt.mem, full);
        try out.appendNTimes(rt.mem, ' ', pad);
    } else {
        try out.appendNTimes(rt.mem, ' ', pad);
        try out.appendSlice(rt.mem, full);
    }
}

/// The `%s` text of a value: strings and symbols directly, anything else through
/// `to_s`, falling back to `Kernel#to_s` when that answers a non-String, as
/// CRuby's `rb_obj_as_string` does.
fn stringBytes(rt: *Runtime, v: Value) Error!Text {
    if (v.isString()) return .of(v);
    if (v.isSymbol()) {
        const enc = rt.symEncoding(v);
        return .{ .bytes = rt.symName(v), .chars = .init(enc, .unknown), .enc = enc };
    }
    const scope = rt.newScope();
    defer scope.release();
    // `to_s` can collect, and the fallback needs the receiver after it.
    const held = scope.holdRef(v);
    const id_to_s = try rt.intern("to_s");
    const s = try rt.dispatch(id_to_s, held.get(), &.{});
    if (s.isString()) return .of(s);
    return .of(try RString.anyToS(rt, held.get()));
}

/// A String's bytes, and how to walk them a character at a time.
const Text = struct {
    bytes: []const u8,
    chars: encoding.chars.Walker,
    enc: encoding.Enc,

    fn of(s: Value) Text {
        const enc = s.encodingIndex();
        return .{ .bytes = s.cast(RString).slice(), .chars = .init(enc, s.coderange()), .enc = enc };
    }
};

fn appendChar(
    rt: *Runtime,
    out: *Out,
    v: Value,
    flags: Flags,
    width: ?usize,
    res_enc: *encoding.Enc,
    res_ascii: *bool,
) Error!void {
    const scope = rt.newScope();
    defer scope.release();
    const held = scope.holdRef(v);

    var utf8_buf: [4]u8 = undefined;
    var char_bytes: []const u8 = "";
    var char_enc: encoding.Enc = res_enc.*;
    var char_count: usize = 0;

    var str_val: ?Value = if (held.get().isString()) held.get() else null;
    if (str_val == null) {
        const id_to_str = try rt.intern("to_str");
        if (try object.RObject.checkRespondTo(rt, held.get(), rt.id2sym(id_to_str))) {
            const conv = try rt.dispatch(id_to_str, held.get(), &.{});
            if (!conv.isString()) {
                return rt.raisef(rt.eTypeError, "can't convert {s} into String ({s}#to_str gives {s})", .{
                    rt.nameOfClassOf(held.get()),
                    rt.nameOfClassOf(held.get()),
                    rt.nameOfClassOf(conv),
                });
            }
            str_val = conv;
        }
    }

    if (str_val) |s| {
        const bytes = s.cast(RString).slice();
        char_enc = s.encodingIndex();
        if (bytes.len > 0) {
            const walker = encoding.chars.Walker.init(char_enc, s.coderange());
            char_bytes = bytes[0..walker.offsetOf(bytes, 1)];
            char_count = 1;
        }
    } else {
        const cp_i64 = try numeric.RNumeric.toLong(rt, held.get());
        if (res_enc.* == .ascii_8bit) {
            if (cp_i64 < 0 or cp_i64 > 255) {
                return rt.raisef(rt.eRangeError, "{d} out of char range", .{cp_i64});
            }
            utf8_buf[0] = @intCast(cp_i64);
            char_bytes = utf8_buf[0..1];
        } else {
            const cp: u21 = std.math.cast(u21, cp_i64) orelse
                return rt.raisef(rt.eRangeError, "{d} out of char range", .{cp_i64});
            const n = std.unicode.utf8Encode(cp, &utf8_buf) catch
                return rt.raisef(rt.eRangeError, "invalid codepoint 0x{x} in UTF-8", .{cp});
            char_bytes = utf8_buf[0..n];
        }
        char_count = 1;
    }

    try mergeEncoding(rt, res_enc, res_ascii, char_enc, char_bytes);
    const pad = (width orelse 0) -| char_count;
    if (flags.minus) {
        try out.appendSlice(rt.mem, char_bytes);
        try out.appendNTimes(rt.mem, ' ', pad);
    } else {
        try out.appendNTimes(rt.mem, ' ', pad);
        try out.appendSlice(rt.mem, char_bytes);
    }
}

// ---- tests ----

const testing = std.testing;
const Process = @import("process.zig").Process;

/// Evaluate `code` and assert it produced `expected` as a String.
fn expectFmt(vm: *Process, mem: std.mem.Allocator, expected: []const u8, code: []const u8) !void {
    const v = try vm.evalString(mem, code);
    try testing.expectEqualStrings(expected, v.cast(RString).slice());
}

test "sprintf: %s width and precision count characters, not bytes" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // An invalid byte counts as one character, as in CRuby.
    try expectFmt(vm, mem, "ok",
        \\bad = "\xff".dup.force_encoding("UTF-8")
        \\got = [format("%5s|", "é"), format("%-5s|", "é"), format("%.2s", "éa"), format("%3.1s|", "日本"),
        \\       format("%4s|", "\u{1f600}"), format("%.1s|", bad + "a"), format("%3s|", bad), format("%.0s|", "é"),
        \\       format("%6.3s|", "aéb日c")]
        \\want = ["    é|", "é    |", "éa", "  日|", "   \u{1f600}|", "\xff|", "  \xff|", "|", "   aéb|"]
        \\got == want ? "ok" : got.inspect
    );
}

test "sprintf: integer, hex, flags, width, precision" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectFmt(vm, mem, "ff", "sprintf('%x', 255)");
    try expectFmt(vm, mem, "FF", "sprintf('%X', 255)");
    try expectFmt(vm, mem, "0xff", "sprintf('%#x', 255)");
    try expectFmt(vm, mem, "000000ff", "sprintf('%08x', 255)");
    try expectFmt(vm, mem, "0b1010", "sprintf('%#b', 10)");
    try expectFmt(vm, mem, "100", "sprintf('%o', 64)");

    try expectFmt(vm, mem, "   42", "sprintf('%5d', 42)");
    try expectFmt(vm, mem, "42   |", "sprintf('%-5d|', 42)");
    try expectFmt(vm, mem, "+42", "sprintf('%+d', 42)");
    try expectFmt(vm, mem, " 42", "sprintf('% d', 42)");
    // The `0` flag yields to a precision, which sets the minimum digit count.
    try expectFmt(vm, mem, "  007", "sprintf('%05.3d', 7)");
    try expectFmt(vm, mem, "-7", "sprintf('%d', -7)");
}

test "sprintf: a negative %x, %o or %b is two's complement unless a sign is asked for" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby.
    try expectFmt(vm, mem,
        \\["..f01", "-ff", "-ff", "0x..f01", "     ..f", "..ffffff", "..ffff", "..f     |", "..70", "..1011", "0b..1011", "..fc00000000000000000", "..F01", "..f", "..f00", "..7", "..1", "..10", "..70", "..f01", "     ..f", "0x..ffff01", "..f0", "..f1", "..fef", "..76000000000000000000000", "..f0000000000000000"]
    ,
        \\[[-255, "%x"], [-255, "%+x"], [-255, "% x"], [-255, "%#x"], [-1, "%8x"], [-1, "%08x"], [-1, "%.6x"], [-1, "%-8x|"], [-8, "%o"], [-5, "%b"],
        \\ [-5, "%#b"], [-2**70, "%x"], [-255, "%X"], [-1, "%x"], [-256, "%x"], [-1, "%o"], [-1, "%b"], [-2, "%b"], [-8, "%#o"], [-255, "%.3x"],
        \\ [-1, "%08.3x"], [-255, "%#010x"], [-16, "%x"], [-15, "%x"], [-17, "%x"], [-2**64, "%o"], [-2**64, "%x"]].map { |n, f| format(f, n) }.inspect
    );
}

test "sprintf: strings, literals, and multiple arguments" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectFmt(vm, mem, "hi!", "sprintf('%s!', 'hi')");
    try expectFmt(vm, mem, "50%", "sprintf('%d%%', 50)");
    try expectFmt(vm, mem, "hex=ff dec=255", "sprintf('hex=%x dec=%d', 255, 255)");
    // `String#%` is the same machinery, reached the other way.
    try expectFmt(vm, mem, "ff", "'%x' % 255");
    // A missing argument is an ArgumentError.
    _ = try vm.expectRaises(mem, vm.eArgumentError(), "sprintf('%d %d', 1)");
}

test "sprintf: %s takes any object through to_s" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectFmt(vm, mem,
        \\["1.0", "1.0e+20", "1180591620717411303424", "[1, \"a\"]", "{a: 1}", "custom", "3/2", "sym", "", "nil", "NaN"]
    ,
        \\o = Object.new
        \\def o.to_s = "custom"
        \\[format("%s", 1.0), format("%s", 1e20), format("%s", 2**70), format("%s", [1, "a"]), format("%s", {a: 1}), format("%s", o),
        \\ format("%s", 3r/2), format("%s", :sym), format("%s", nil), format("%p", nil), format("%s", Float::NAN)].inspect
    );
}

test "sprintf: float conversions" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby.
    try expectFmt(vm, mem, "3.141590", "sprintf('%f', 3.14159)");
    try expectFmt(vm, mem, "3.14", "sprintf('%.2f', 3.14159)");
    try expectFmt(vm, mem, "     3.142", "sprintf('%10.3f', 3.14159)");
    try expectFmt(vm, mem, "3.142     ", "sprintf('%-10.3f', 3.14159)");
    try expectFmt(vm, mem, "000003.142", "sprintf('%010.3f', 3.14159)");
    try expectFmt(vm, mem, "+3.10", "sprintf('%+.2f', 3.1)");
    try expectFmt(vm, mem, " 3.10", "sprintf('% .2f', 3.1)");
    try expectFmt(vm, mem, "-0003.10", "sprintf('%08.2f', -3.1)");
    try expectFmt(vm, mem, "100.0", "sprintf('%.1f', 99.99)");

    // An Integer argument is taken as a double.
    try expectFmt(vm, mem, "42.000000", "sprintf('%f', 42)");

    // Scientific, with the signed two-digit exponent C and Ruby print.
    try expectFmt(vm, mem, "1.234568e+03", "sprintf('%e', 1234.5678)");
    try expectFmt(vm, mem, "1.23e+03", "sprintf('%.2e', 1234.5678)");
    try expectFmt(vm, mem, "1.230000E-04", "sprintf('%E', 0.000123)");
    try expectFmt(vm, mem, "0.000000e+00", "sprintf('%e', 0.0)");

    // `%g` picks the notation and drops trailing zeros unless `#` keeps them.
    try expectFmt(vm, mem, "1234.57", "sprintf('%g', 1234.5678)");
    try expectFmt(vm, mem, "0.000123", "sprintf('%g', 0.000123)");
    try expectFmt(vm, mem, "1.23457e+08", "sprintf('%g', 123456789.0)");
    try expectFmt(vm, mem, "1.23e+03", "sprintf('%.3g', 1234.5678)");
    try expectFmt(vm, mem, "1.50000", "sprintf('%#g', 1.5)");
    try expectFmt(vm, mem, "1.23E-05", "sprintf('%G', 0.0000123)");
}

test "sprintf: infinity and NaN print as Inf and NaN, padded with spaces" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby; C would print inf and nan.
    try expectFmt(vm, mem,
        \\["Inf", "-Inf", "NaN", "  Inf", "+Inf", "      -Inf", "Inf   |", " NaN", "Inf", "NaN", "+NaN", "Inf", "     NaN", "+Inf   |"]
    ,
        \\i = Float::INFINITY
        \\n = Float::NAN
        \\[["%f", i], ["%e", -i], ["%g", n], ["%5.1f", i], ["%+f", i], ["%010f", -i], ["%-6f|", i], ["% f", n], ["%E", i], ["%G", -n],
        \\ ["%+e", n], ["%#g", i], ["%08.3e", n], ["%-+7f|", i]].map { |f, x| format(f, x) }.inspect
    );
}

test "sprintf: float digits come from the exact binary value" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // What `std.fmt.float` cannot do, and why these ride libc: `0.1` expands past
    // its shortest form, and a tie goes to even rather than away from zero.
    try expectFmt(vm, mem, "0.10000000000000000555", "sprintf('%.20f', 0.1)");
    try expectFmt(vm, mem, "0.12", "sprintf('%.2f', 0.125)");
    try expectFmt(vm, mem, "0", "sprintf('%.0f', 0.5)");
    try expectFmt(vm, mem, "2", "sprintf('%.0f', 2.5)");
    try expectFmt(vm, mem, "4", "sprintf('%.0f', 3.5)");
    // Below the tie by a hair, so it rounds down however close it looks.
    try expectFmt(vm, mem, "1.00", "sprintf('%.2f', 1.005)");
}

test "sprintf: %a prints the exact binary value in hex, as CRuby's BSD printf does" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Subnormals normalized, precision rounding half to even and carrying into
    // the exponent, and the padding zeros after the 0x.
    try expectFmt(vm, mem,
        \\["0x1p+0", "-0x1.8p+0", "0x1p-1074", "0x1p-1023", "0x1.fffffffffffffp+1023", "0x1.999999999999ap-4", "-0x0p+0", "0X1.8P+1", "0x1.000p+1024", "0x1.p-3", "0x1p+1", "0x1.0p+1", "0x1.0p+0", "0x1.2p+0", "0x1.0000000000000p-1074", "0x1.00000000000000000000p+0", "+0x1p+0", " 0x1p+0", "      0x1p+0|", "0x1p+0      |", "-0x000001p+0", "Inf", "-Inf", "NaN", "0x1p+0"]
    ,
        \\[format("%a", 1.0), format("%a", -1.5), format("%a", 5e-324), format("%a", 1.1125369292536007e-308), format("%a", Float::MAX),
        \\ format("%a", 0.1), format("%a", -0.0), format("%A", 3.0), format("%.3a", Float::MAX), format("%#.0a", 0.1), format("%.0a", 1.5),
        \\ format("%.1a", 1.96875), format("%.1a", 1.03125), format("%.1a", 1.09375), format("%.13a", 5e-324), format("%.20a", 1.0),
        \\ format("%+a", 1.0), format("% a", 1.0), format("%12a|", 1.0), format("%-12a|", 1.0), format("%012a", -1.0),
        \\ format("%a", Float::INFINITY), format("%a", -Float::INFINITY), format("%a", Float::NAN), format("%a", 1)].inspect
    );
}

test "sprintf: a float directive refuses a non-numeric argument" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // As Float() refuses them, in CRuby's words.
    const ex = try vm.expectRaises(mem, vm.eArgumentError(), "sprintf('%f', 'x')");
    try testing.expectEqualStrings("invalid value for Float(): \"x\"", ex.getMessage().?.slice());
    const nil_ex = try vm.expectRaises(mem, vm.eTypeError(), "sprintf('%f', nil)");
    try testing.expectEqualStrings("can't convert nil into Float", nil_ex.getMessage().?.slice());
}

test "sprintf: String#% spreads an Array across the directives" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectFmt(vm, mem, "a-b", "'%s-%s' % ['a', 'b']");
    try expectFmt(vm, mem, "000000ff-0010", "'%08x-%04x' % [255, 16]");
    try expectFmt(vm, mem, "3 apples, 5.50 oranges", "'%d apples, %.2f oranges' % [3, 5.5]");

    // A lone non-Array argument is still one argument, and one that happens to be
    // a String stays a String.
    try expectFmt(vm, mem, "plain", "'%s' % 'plain'");
    try expectFmt(vm, mem, "99.50%", "'%.2f%%' % 99.5");
}

test "sprintf: arguments convert through Float() and Integer(), as in CRuby" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Every expectation here was taken from CRuby.
    try expectFmt(vm, mem,
        \\["1180591620717411303424.000000", "1.180592e+21", "1.500000", "1.5", "31", "1", "100000000000000000000", "ff", "1000", "-3", "TypeError", "ArgumentError", "FloatDomainError"]
    ,
        \\ok = [["%f", 2**70], ["%e", 2**70], ["%f", "1.5"], ["%.1f", 3r/2], ["%d", "0x1f"], ["%d", 3r/2], ["%d", 1e20], ["%x", "255"],
        \\      ["%d", "1_000"], ["%d", -3.7]].map { |f, x| format(f, x) }
        \\bad = [nil, "x", Float::NAN].map { |x| begin; format("%d", x); rescue => e; e.class.name; end }
        \\(ok + bad).inspect
    );
}
