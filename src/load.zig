const std = @import("std");
const builtin = @import("builtin");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const Compiler = @import("frontend/compiler.zig").Compiler;
const RISeq = @import("iseq.zig").RISeq;
const RArray = @import("array.zig").RArray;
const RClass = @import("class.zig").RClass;
const RCRef = @import("method.zig").RCRef;
const handle = @import("handle.zig");
const object = @import("object.zig");
const io = @import("io.zig");
const encoding = @import("encoding.zig");
const embedded = @import("embedded.zig");
const iseq_binary = @import("iseq_binary.zig");
const vm_interp = @import("backends/vm/interpreter.zig");

const LoadMode = union(enum) {
    require,
    load: struct { wrap: Value, internal: bool },
};

/// `Primitive.rb_lazy_builtin_index(name)` — index into `lazy_builtins`, or nil.
pub fn builtinLazyBuiltinIndex(rt: *Runtime, name_arg: Value) Error!Value {
    const name: []const u8 = if (name_arg.isSymbol())
        rt.symName(name_arg)
    else if (name_arg.isString())
        name_arg.cast(RString).slice()
    else
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Symbol", .{rt.nameOfClassOf(name_arg)});

    const idx = rt.shared.lazy_builtins.findIndex(name) orelse return .qnil;
    return Value.fromInt(@intCast(idx));
}

/// `Primitive.rb_load_lazy_builtin(index)` — deserialize and evaluate a lazy builtin.
pub fn builtinLoadLazyBuiltin(rt: *Runtime, index_arg: Value) Error!Value {
    if (!index_arg.isFixnum()) return rt.raiseWith(rt.eArgumentError, "invalid lazy builtin index");
    const raw = index_arg.toInt();
    if (raw < 0 or raw >= rt.shared.lazy_builtins.entries.len) {
        return rt.raiseWith(rt.eArgumentError, "lazy builtin index out of range");
    }
    const entry = rt.shared.lazy_builtins.entries[@intCast(raw)];

    var scope = rt.newScope();
    defer scope.release();
    const prev_wrapper = scope.holdRef(rt.scheduler.current.top_wrapper);
    const prev_self = scope.holdRef(rt.scheduler.current.top_self);
    defer {
        rt.scheduler.current.top_wrapper = prev_wrapper.get();
        rt.scheduler.current.top_self = prev_self.get();
    }
    rt.scheduler.current.top_wrapper = .qnil;

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const raw_bytes = rt.shared.lazy_builtins.decompress(arena.allocator(), entry) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rt.raisef(rt.eLoadError, "cannot decompress builtin {s} ({t})", .{ entry.path, err }),
    };
    const iseqs = iseq_binary.load(arena.allocator(), rt, &scope, raw_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rt.raisef(rt.eLoadError, "cannot load builtin {s} ({t})", .{ entry.path, err }),
    };
    if (iseqs.len != 1) return rt.raisef(rt.eLoadError, "corrupt builtin {s}", .{entry.path});
    const iseq = iseqs[0];

    const prev_booting = rt.booting;
    rt.booting = true;
    defer rt.booting = prev_booting;
    _ = try runTopLevel(rt, iseq.get());
    vm_interp.link(rt, iseq.get().cast(RISeq));
    try rt.checkBuiltinSignatures();
    return .qtrue;
}

/// `Primitive.rb_require_file(path)`
pub fn builtinRequireFile(rt: *Runtime, path_arg: Value) Error!Value {
    return loadFile(rt, path_arg, .require);
}

/// `Primitive.rb_dlopen_now_error(path)`: nil if the library at `path` loads with
/// every symbol bound against this process, else `dlerror`'s reason. `require` binds
/// lazily, so it can't tell; mkmf asks this to learn whether a link test would run.
pub fn builtinDlopenNowError(rt: *Runtime, path_arg: Value) Error!Value {
    if (!path_arg.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    // Only macOS's `TRY_LINK` asks, and there is no `dlopen` to call on Windows.
    if (builtin.os.tag == .windows) return rt.newString("dlopen is not available on this platform");
    const path_z = try rt.mem.dupeSentinel(u8, path_arg.cast(RString).slice(), 0);
    defer rt.mem.free(path_z);
    // Left open: a library can register an atexit handler (libxml2 does), which
    // would then run from unmapped code. The child that asks exits right after.
    if (std.c.dlopen(path_z, .{ .NOW = true }) != null) return .qnil;
    const reason: []const u8 = if (std.c.dlerror()) |e| std.mem.span(e) else "dlopen failed";
    return rt.newString(reason);
}

/// `Primitive.rb_load_file(path, wrap, internal)`
pub fn builtinLoadFile(rt: *Runtime, path_arg: Value, wrap_arg: Value, internal_arg: Value) Error!Value {
    return loadFile(rt, path_arg, .{ .load = .{ .wrap = wrap_arg, .internal = internal_arg.isTruthy() } });
}

fn loadFile(rt: *Runtime, path_arg: Value, mode: LoadMode) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }

    // Copied out before anything allocates: compiling moves the heap, and both the
    // path and the source outlive that.
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path_in = path_arg.cast(RString).slice();
    if (path_in.len >= pathbuf.len) return rt.raiseWith(rt.eLoadError, "path too long");
    @memcpy(pathbuf[0..path_in.len], path_in);
    pathbuf[path_in.len] = 0;
    const path = pathbuf[0..path_in.len];
    const path_z: [*:0]const u8 = @ptrCast(&pathbuf);

    var scope = rt.newScope();
    defer scope.release();
    const wrap = switch (mode) {
        .require => null,
        .load => |l| scope.holdRef(l.wrap),
    };
    const internal = switch (mode) {
        .require => false,
        .load => |l| l.internal,
    };
    const prev_wrapper = scope.holdRef(rt.scheduler.current.top_wrapper);
    const prev_self = scope.holdRef(rt.scheduler.current.top_self);
    defer {
        rt.scheduler.current.top_wrapper = prev_wrapper.get();
        rt.scheduler.current.top_self = prev_self.get();
    }
    if (mode == .require) {
        // CRuby clears only `top_wrapper` across `require`, leaving `top_self` intact.
        rt.scheduler.current.top_wrapper = .qnil;
    }

    if (findEmbedded(rt, path)) |entry| {
        return loadEmbedded(rt, entry, path, wrap, internal, &scope);
    }

    if (namesDylibFile(path)) {
        return loadCExt(rt, path_z, path, wrap);
    }

    const src = try readFile(rt, path_z, path);
    defer rt.mem.free(src);

    try checkWrapArg(rt, wrap);

    // Held across `newFrameEntry` and wrapper setup, which allocate.
    const iseq = scope.holdRef(Compiler.compileStringWithLabel(rt.mem, rt, src, path, "<top (required)>") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RubyException => return error.RubyException,
        else => return rt.raisef(rt.eScriptError, "cannot compile {s} ({t})", .{ path, err }),
    });
    if (std.Io.Dir.cwd().realPathFileAlloc(rt.io, path, rt.mem)) |real| {
        defer rt.mem.free(real);
        const abs_id = try rt.intern(real);
        iseq.get().cast(RISeq).setAbsolutePathTree(abs_id);
    } else |_| {}

    if (wrap) |w| {
        if (w.get().isTruthy()) {
            const wrapper = scope.holdRef(if (w.get().isModule()) w.get() else try RClass.initModule(rt, .qnil, rt.cModule));
            const new_self = scope.holdRef(try object.objClone(rt, rt.top_self));
            const sclass = scope.holdRef(try rt.singletonClassOf(new_self.get()));
            try rt.includeModule(sclass.get(), wrapper.get());
            rt.scheduler.current.top_wrapper = wrapper.get();
            rt.scheduler.current.top_self = new_self.get();
        }
    }

    _ = try runTopLevel(rt, iseq.get());
    return .qtrue;
}

fn loadEmbedded(rt: *Runtime, entry: embedded.Entry, path: []const u8, wrap: ?handle.Ref, internal: bool, scope: *handle.Scope) Error!Value {
    try checkWrapArg(rt, wrap);

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();

    const raw_bytes = rt.shared.embedded.decompress(arena.allocator(), entry) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rt.raisef(rt.eLoadError, "cannot decompress embedded {s} ({t})", .{ path, err }),
    };
    const iseqs = iseq_binary.load(arena.allocator(), rt, scope, raw_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rt.raisef(rt.eLoadError, "cannot load embedded {s} ({t})", .{ path, err }),
    };
    if (iseqs.len != 1) return rt.raisef(rt.eLoadError, "corrupt embedded {s}", .{path});
    const iseq = iseqs[0];

    var ibuf: [std.fs.max_path_bytes + 12]u8 = undefined;
    const display_path = if (internal)
        std.fmt.bufPrint(&ibuf, "<internal:{s}>", .{path}) catch
            return rt.raiseWith(rt.eLoadError, "path too long")
    else
        path;
    const path_id = try rt.intern(display_path);
    const path_str = try rt.newFrozenString(display_path);
    iseq.get().cast(RISeq).setPathTree(rt, path_id, path_str);

    if (wrap) |w| {
        if (w.get().isTruthy()) {
            const wrapper = scope.holdRef(if (w.get().isModule()) w.get() else try RClass.initModule(rt, .qnil, rt.cModule));
            const new_self = scope.holdRef(try object.objClone(rt, rt.top_self));
            const sclass = scope.holdRef(try rt.singletonClassOf(new_self.get()));
            try rt.includeModule(sclass.get(), wrapper.get());
            rt.scheduler.current.top_wrapper = wrapper.get();
            rt.scheduler.current.top_self = new_self.get();
        }
    }

    vm_interp.link(rt, iseq.get().cast(RISeq));
    _ = try runTopLevel(rt, iseq.get());
    return .qtrue;
}

/// A compiled program run the way `load` runs a file: current top-level `self`
/// and cref (wrapped in `top_wrapper` when inside a wrapped `load`).
fn runTopLevel(rt: *Runtime, iseq_val: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const iseq = scope.holdRef(iseq_val);
    const wrapper = rt.topWrapper();
    const cref = if (wrapper.isHeapObject())
        try RCRef.init(rt, wrapper, rt.top_cref, .private)
    else
        rt.top_cref;
    const method = try rt.newFrameEntry(iseq.get(), cref);
    return rt.vm.callISeqMethod(method, rt.currentTopSelf(), &.{});
}

/// `Primitive.rb_iseq_compile(src, path)`: `src` compiled as a top-level program.
pub fn builtinIseqCompile(rt: *Runtime, src: Value, path: Value) Error!Value {
    if (!src.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(src)});
    if (!path.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path)});

    // Copied out: compiling moves the heap.
    const code = try rt.mem.dupe(u8, src.cast(RString).slice());
    defer rt.mem.free(code);
    const name = try rt.mem.dupe(u8, path.cast(RString).slice());
    defer rt.mem.free(name);

    return Compiler.compileStringNamed(rt.mem, rt, code, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RubyException => return error.RubyException,
        else => return rt.raisef(rt.eScriptError, "cannot compile {s} ({t})", .{ name, err }),
    };
}

/// `Primitive.rb_iseq_eval(iseq)`
pub fn builtinIseqEval(rt: *Runtime, iseq: Value) Error!Value {
    return runTopLevel(rt, iseq);
}

// FIXME: I think we can implement this in Ruby eventually
pub fn builtinExpandRelative(rt: *Runtime, feature_arg: Value) Error!Value {
    if (!feature_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(feature_arg)});
    }
    const vm = rt.vm;
    const iseq = vm.callerIseq() orelse
        return rt.raiseWith(rt.eLoadError, "cannot infer basepath of caller file");
    if (std.fs.path.isAbsolute(feature_arg.cast(RString).slice())) {
        var out: [std.fs.max_path_bytes * 2]u8 = undefined;
        return rt.newString(expand(feature_arg.cast(RString).slice(), &out) orelse return rt.raiseWith(rt.eLoadError, "path too long"));
    }

    const caller = rt.shared.symbols.nameOf(iseq.origin_path);
    const feature = feature_arg.cast(RString).slice();

    if (findEmbedded(rt, caller) != null) {
        const dir = std.fs.path.dirname(caller) orelse "";
        var resbuf: [std.fs.max_path_bytes * 2]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&resbuf);
        const resolved = std.fs.path.resolve(fba.allocator(), &.{ dir, feature }) catch
            return rt.raiseWith(rt.eLoadError, "path too long");
        return try rt.newString(resolved);
    }

    // Relative to the real path of the calling file. An `eval` can be given the name of
    // a file that isn't there, and that is relative to the working directory.
    if (std.mem.startsWith(u8, caller, "(eval at ")) return rt.raiseWith(rt.eLoadError, "cannot infer basepath");
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (caller.len >= pathbuf.len) return rt.raiseWith(rt.eLoadError, "path too long");
    @memcpy(pathbuf[0..caller.len], caller);
    pathbuf[caller.len] = 0;
    var real: [std.fs.max_path_bytes]u8 = undefined;
    const file = if (std.c.realpath(@ptrCast(&pathbuf), &real)) |r| std.mem.span(r) else caller;

    var joined: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&joined, "{s}/{s}", .{ std.fs.path.dirname(file) orelse (if (std.fs.path.isAbsolute(file)) "/" else "."), feature }) catch
        return rt.raiseWith(rt.eLoadError, "path too long");
    var out: [std.fs.max_path_bytes * 2]u8 = undefined;
    return rt.newString(expand(path, &out) orelse return rt.raiseWith(rt.eLoadError, "path too long"));
}

/// `Primitive.rb_file_dirname(path)` — `File.dirname`, a pure string operation.
pub fn builtinFileDirname(rt: *Runtime, path_arg: Value) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }
    // `dir` slices into the argument, so copy it out before `newString` can move
    // the heap. A directory part over the path limit is not a real path.
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_arg.cast(RString).slice();
    var dir = std.fs.path.dirname(path) orelse if (path.len > 0 and path[0] == '/') "/" else ".";
    const leading = std.mem.indexOfNone(u8, dir, "/") orelse dir.len;
    if (leading > 1) dir = dir[leading - 1 ..];
    if (dir.len >= buf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
    @memcpy(buf[0..dir.len], dir);
    return try rt.newString(buf[0..dir.len]);
}

/// `Primitive.rb_file_basename(path, suffix)`
pub fn builtinFileBasename(rt: *Runtime, path_arg: Value, suffix_arg: Value) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }
    const path = path_arg.cast(RString).slice();
    if (path.len == 0) return try rt.newString("");
    var all_slashes = true;
    for (path) |c| {
        if (c != '/') {
            all_slashes = false;
            break;
        }
    }
    if (all_slashes) return try rt.newString("/");

    var base = std.fs.path.basename(path);
    if (!suffix_arg.isNil()) {
        if (!suffix_arg.isString()) {
            return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(suffix_arg)});
        }
        const suffix = suffix_arg.cast(RString).slice();
        if (std.mem.eql(u8, suffix, ".*")) {
            if (std.mem.lastIndexOfScalar(u8, base, '.')) |dot| {
                if (dot > 0) base = base[0..dot];
            }
        } else if (std.mem.endsWith(u8, base, suffix) and !std.mem.eql(u8, base, suffix)) {
            base = base[0 .. base.len - suffix.len];
        }
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (base.len >= buf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
    @memcpy(buf[0..base.len], base);
    return try rt.newString(buf[0..base.len]);
}

/// `path` made absolute against `dir`, or the cwd. `~` is the caller's to expand.
pub fn builtinFileExpandPath(rt: *Runtime, path_arg: Value, dir_arg: Value) Error!Value {
    if (!path_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path_arg)});
    }

    // A relative path joins `dir`, so the two encodings have to agree.
    const path_in = path_arg.cast(RString).slice();
    const relative = path_in.len == 0 or path_in[0] != '/';
    const enc = if (relative and dir_arg.isString()) try encoding.check(rt, dir_arg, path_arg) else path_arg.encodingIndex();

    // Copy the path out before any allocation below can move the heap. `check`
    // only allocates to raise, so `path_in` is still good.
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (path_in.len >= pathbuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
    @memcpy(pathbuf[0..path_in.len], path_in);
    const path: []const u8 = pathbuf[0..path_in.len];

    // The base for a relative path: `dir` when it is a String, else the cwd (which
    // `std.fs.path.resolve` supplies for an all-relative set).
    var dirbuf: [std.fs.max_path_bytes]u8 = undefined;
    var dir: ?[]const u8 = null;
    if (dir_arg.isString()) {
        const d = dir_arg.cast(RString).slice();
        if (d.len >= dirbuf.len) return rt.raiseWith(rt.eArgumentError, "path too long");
        @memcpy(dirbuf[0..d.len], d);
        dir = dirbuf[0..d.len];
    }

    // The base for a relative `path`: `dir` if given, otherwise the cwd. `resolve`
    // makes the whole thing absolute; an absolute `path` just ignores the base.
    var cwdbuf: [std.fs.max_path_bytes]u8 = undefined;
    const base: []const u8 = dir orelse io.cwd(&cwdbuf) orelse
        return rt.raiseWith(rt.eArgumentError, "cannot determine current directory");

    var resbuf: [std.fs.max_path_bytes * 3]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&resbuf);
    const abs = std.fs.path.resolve(fba.allocator(), &.{ base, path }) catch
        return rt.raiseWith(rt.eArgumentError, "path too long");
    // Leading slashes beyond the first survive, since `//` may name something else.
    const root = if (relative) base else path;
    const extra = (std.mem.indexOfNone(u8, root, "/") orelse root.len) -| 1;
    if (extra == 0 or abs.len == 0) return try rt.newStringIn(abs, enc);
    const out = fba.allocator().alloc(u8, extra + abs.len) catch
        return rt.raiseWith(rt.eArgumentError, "path too long");
    @memset(out[0..extra], '/');
    @memcpy(out[extra..], abs);
    return try rt.newStringIn(out, enc);
}

/// `Primitive.rb_find_feature(feature, exact)` — canonical absolute path, or nil.
/// `exact` looks for the name as given, with no `.rb` tried: what `load` wants.
///
/// A feature with a directory part resolves against the cwd; a bare one is looked up
/// in `$LOAD_PATH`. A feature naming a `.rb` file is looked for under that name; any
/// other gets `.rb` appended. A candidate the file system cannot load is skipped.
pub fn builtinFindFeature(rt: *Runtime, feature_arg: Value, exact_arg: Value) Error!Value {
    if (!feature_arg.isString()) {
        return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(feature_arg)});
    }

    // Copied out first: resolving allocates the result string, which can move this.
    var featbuf: [std.fs.max_path_bytes]u8 = undefined;
    const feature_in = feature_arg.cast(RString).slice();
    if (feature_in.len >= featbuf.len) return .qnil;
    @memcpy(featbuf[0..feature_in.len], feature_in);
    const feature = featbuf[0..feature_in.len];

    if (exact_arg.isTruthy() or namesRubyFile(feature) or namesDylibFile(feature)) return search(rt, feature, .none);
    // A Ruby file anywhere on `$LOAD_PATH` comes before an extension.
    const ruby = try search(rt, feature, .ruby);
    return if (ruby.isNil()) search(rt, feature, .native) else ruby;
}

/// What to append to the name of a feature.
const Suffix = enum { none, ruby, native };

fn search(rt: *Runtime, feature: []const u8, suffix: Suffix) Error!Value {
    if (isPathish(feature)) {
        if (try resolveEmbedded(rt, feature, suffix)) |found| return found;
        return resolve(rt, feature, suffix);
    }

    const scope = rt.newScope();
    defer scope.release();
    const load_path = scope.holdRef(try loadPath(rt));
    if (!load_path.get().isArray()) return .qnil;

    var i: usize = 0;
    while (i < load_path.get().cast(RArray).len()) : (i += 1) {
        const entry = try load_path.get().cast(RArray).get(@intCast(i));
        if (!entry.isString()) continue;

        // Joined into a buffer, not a Ruby String: allocating here would move the array.
        var joined: [std.fs.max_path_bytes]u8 = undefined;
        const dir_len = entry.cast(RString).slice().len;
        const candidate = std.fmt.bufPrint(&joined, "{s}/{s}", .{ entry.cast(RString).slice(), feature }) catch continue;
        if (try resolveEmbedded(rt, candidate, suffix)) |found| return found;
        const found = try resolve(rt, candidate, suffix);
        if (found.isNil()) continue;

        // Symlinks in the entry are followed, but not one in the feature.
        joined[dir_len] = 0;
        var realdir: [std.fs.max_path_bytes]u8 = undefined;
        const real = std.mem.span(std.c.realpath(@ptrCast(&joined), &realdir) orelse return found);
        var path: [std.fs.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&path, "{s}/{s}", .{ if (real.len == 1) "" else real, feature }) catch return found;
        return resolve(rt, full, suffix);
    }
    return .qnil;
}

/// `$LOAD_PATH` with Strings for the entries that are something else, such as a Pathname.
/// Kept for `isFeature`, which can't convert them itself.
fn loadPath(rt: *Runtime) Error!Value {
    const original = rt.globalGet(.@"$LOAD_PATH");
    rt.load_path = original;
    if (!original.isArray()) return original;
    for (original.cast(RArray).slice()) |entry| {
        if (!entry.isString()) break;
    } else return original;

    const scope = rt.newScope();
    defer scope.release();
    const from = scope.hold(RArray, original);
    const file = scope.holdRef(rt.cObject.cast(RClass).constGet(try rt.intern("File")).?);
    const converted = scope.hold(RArray, try rt.newArray(from.ptr().len()));
    var i: usize = 0;
    // A `to_path` can change `$LOAD_PATH`.
    while (i < from.ptr().len()) : (i += 1) {
        const entry = from.ptr().slice()[i];
        const path = if (entry.isString()) entry else try rt.callRuby(file.get(), "path", &.{entry});
        try converted.ptr().push(rt, path);
    }
    rt.load_path = converted.get();
    return converted.get();
}

/// `Primitive.rb_feature_loaded(feature)`: whether `$LOADED_FEATURES` has the Ruby file
/// that `feature` names, under that name or in any directory on `$LOAD_PATH`. The file
/// needn't be the one that a search would find now.
pub fn builtinFeatureLoaded(rt: *Runtime, feature_arg: Value) Error!Value {
    const scope = rt.newScope();
    defer scope.release();
    const feature_h = scope.hold(RString, feature_arg);
    const load_path = try loadPath(rt);
    const features = rt.globalGet(.@"$LOADED_FEATURES");
    if (!features.isArray()) return .qfalse;
    const feature = feature_h.ptr().slice();
    if (namesDylibFile(feature)) return .qfalse;
    const stem = if (namesRubyFile(feature)) feature[0 .. feature.len - 3] else feature;

    // Nothing from here on allocates, so nothing moves.
    for (features.cast(RArray).slice()) |loaded| {
        if (!loaded.isString()) continue;
        const path = loaded.cast(RString).slice();
        if (!std.mem.endsWith(u8, path, ".rb")) continue;
        const loaded_stem = path[0 .. path.len - 3];
        if (!std.mem.endsWith(u8, loaded_stem, stem)) continue;
        if (loaded_stem.len == stem.len) return .qtrue;
        if (isPathish(feature)) continue;
        const dir = loaded_stem[0 .. loaded_stem.len - stem.len];
        if (dir.len < 2 or dir[dir.len - 1] != '/' or !load_path.isArray()) continue;
        if (onLoadPath(load_path, dir[0 .. dir.len - 1])) return .qtrue;
    }
    return .qfalse;
}

fn onLoadPath(load_path: Value, dir: []const u8) bool {
    const entries = load_path.cast(RArray).slice();
    for (entries) |entry| {
        if (entry.isString() and std.mem.eql(u8, entry.cast(RString).slice(), dir)) return true;
    }
    // An entry may go through a symlink, or be relative.
    for (entries) |entry| {
        if (!entry.isString()) continue;
        var entry_z: [std.fs.max_path_bytes]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&entry_z, "{s}", .{entry.cast(RString).slice()}, 0) catch continue;
        var real: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = std.c.realpath(z, &real) orelse continue;
        if (std.mem.eql(u8, std.mem.span(resolved), dir)) return true;
    }
    return false;
}

fn findEmbedded(rt: *Runtime, candidate: []const u8) ?embedded.Entry {
    if (rt.shared.embedded.find(candidate)) |entry| return entry;
    if (rt.shared.lib_prefix) |lib_prefix| {
        if (candidate.len > lib_prefix.len + 1 and
            std.mem.startsWith(u8, candidate, lib_prefix) and
            candidate[lib_prefix.len] == '/')
        {
            return rt.shared.embedded.find(candidate[lib_prefix.len + 1 ..]);
        }
    }
    return null;
}

fn resolveEmbedded(rt: *Runtime, candidate: []const u8, suffix: Suffix) Error!?Value {
    if (findEmbedded(rt, candidate) != null) {
        return try rt.newString(candidate);
    }
    if (suffix == .ruby) {
        var with_ext: [std.fs.max_path_bytes]u8 = undefined;
        if (candidate.len + 3 < with_ext.len) {
            @memcpy(with_ext[0..candidate.len], candidate);
            @memcpy(with_ext[candidate.len..][0..3], ".rb");
            const cand_rb = with_ext[0 .. candidate.len + 3];
            if (findEmbedded(rt, cand_rb) != null) {
                return try rt.newString(cand_rb);
            }
        }
    }
    return null;
}

fn namesRubyFile(feature: []const u8) bool {
    const base = feature[if (std.mem.lastIndexOfScalar(u8, feature, '/')) |i| i + 1 else 0..];
    return std.mem.endsWith(u8, base, ".rb");
}

fn namesDylibFile(feature: []const u8) bool {
    const base = feature[if (std.mem.lastIndexOfScalar(u8, feature, '/')) |i| i + 1 else 0..];
    return std.mem.endsWith(u8, base, ".bundle") or
        std.mem.endsWith(u8, base, ".so") or
        std.mem.endsWith(u8, base, ".dylib");
}

fn checkWrapArg(rt: *Runtime, wrap: ?handle.Ref) Error!void {
    if (wrap) |w| {
        if (w.get().isModule() and w.get().cast(RClass).is_refinement) {
            return rt.raiseWith(rt.eArgumentError, "refinement module is not allowed");
        }
    }
}

fn loadCExt(rt: *Runtime, path_z: [*:0]const u8, path: []const u8, wrap: ?handle.Ref) Error!Value {
    var lib = std.DynLib.openZ(path_z) catch |err| {
        return rt.raisef(rt.eLoadError, "cannot load {s}: {s}", .{ path, @errorName(err) });
    };
    checkWrapArg(rt, wrap) catch |err| {
        lib.close();
        return err;
    };

    const filename = std.fs.path.basename(path);
    const stem = if (std.mem.lastIndexOfScalar(u8, filename, '.')) |dot|
        filename[0..dot]
    else
        filename;

    const init_sym = rt.mem.allocSentinel(u8, stem.len + 5, 0) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer rt.mem.free(init_sym);
    _ = std.fmt.bufPrint(init_sym, "Init_{s}", .{stem}) catch
        return rt.raiseWith(rt.eLoadError, "extension name too long");

    const InitFn = *const fn () callconv(.c) void;
    const init_fn = lib.lookup(InitFn, init_sym) orelse {
        return rt.raisef(rt.eLoadError, "cannot find {s} in {s}", .{ init_sym, path });
    };

    const bridge = @import("capi/bridge.zig");
    bridge.setCurrentRuntime(rt);

    var c_frame = bridge.CCallFrame{
        .prev = rt.vm.ec.c_call_frame,
        .entry_sp = bridge.readSp(),
    };
    rt.vm.ec.c_call_frame = &c_frame;
    defer rt.vm.ec.c_call_frame = c_frame.prev;

    try bridge.callCInit(init_fn);
    return .qtrue;
}

fn resolve(rt: *Runtime, candidate: []const u8, suffix: Suffix) Error!Value {
    // Named outright, so there is no second candidate to fall back to
    // (except `.so` -> `.bundle` on macOS, matching CRuby).
    if (suffix == .none) {
        if (try canonicalize(rt, candidate)) |c| return c;
        if (builtin.os.tag == .macos and std.mem.endsWith(u8, candidate, ".so")) {
            var with_bundle: [std.fs.max_path_bytes]u8 = undefined;
            const stem_len = candidate.len - 3;
            if (stem_len + ".bundle".len < with_bundle.len) {
                @memcpy(with_bundle[0..stem_len], candidate[0..stem_len]);
                @memcpy(with_bundle[stem_len..][0..".bundle".len], ".bundle");
                if (try canonicalize(rt, with_bundle[0 .. stem_len + ".bundle".len])) |c| return c;
            }
        }
        return .qnil;
    }

    var with_ext: [std.fs.max_path_bytes]u8 = undefined;

    if (suffix == .ruby) {
        if (candidate.len + 3 >= with_ext.len) return .qnil;
        @memcpy(with_ext[0..candidate.len], candidate);
        @memcpy(with_ext[candidate.len..][0..3], ".rb");
        if (try canonicalize(rt, with_ext[0 .. candidate.len + 3])) |c| return c;
        return .qnil;
    }

    // The platform's own extension dlext (.bundle on macOS, .so on Linux)
    const dlext = switch (builtin.os.tag) {
        .macos => ".bundle",
        else => ".so",
    };
    if (candidate.len + dlext.len < with_ext.len) {
        @memcpy(with_ext[0..candidate.len], candidate);
        @memcpy(with_ext[candidate.len..][0..dlext.len], dlext);
        if (try canonicalize(rt, with_ext[0 .. candidate.len + dlext.len])) |c| return c;
    }

    // Or .so on macOS
    if (builtin.os.tag == .macos and candidate.len + 3 < with_ext.len) {
        @memcpy(with_ext[0..candidate.len], candidate);
        @memcpy(with_ext[candidate.len..][0..3], ".so");
        if (try canonicalize(rt, with_ext[0 .. candidate.len + 3])) |c| return c;
    }

    return .qnil;
}

/// The absolute form of a path `require` may load, or null. Both halves matter: a
/// name that resolves but cannot be loaded — a directory, or a file this process
/// cannot open — is not a hit, and the search moves on to the next candidate.
fn canonicalize(rt: *Runtime, path: []const u8) Error!?Value {
    var out: [std.fs.max_path_bytes * 2]u8 = undefined;
    // Expanded before the check: after a symlink, `..` can mean another directory.
    const expanded = expand(path, &out) orelse return null;
    var path_z: [std.fs.max_path_bytes]u8 = undefined;
    if (!loadable(std.fmt.bufPrintSentinel(&path_z, "{s}", .{expanded}, 0) catch return null)) return null;
    return try rt.newString(expanded);
}

/// `path` without `.` and `..`, from the working directory if it's relative.
fn expand(path: []const u8, out: []u8) ?[]const u8 {
    var fba: std.heap.FixedBufferAllocator = .init(out);
    if (std.fs.path.isAbsolute(path)) return std.fs.path.resolve(fba.allocator(), &.{path}) catch null;
    var cwdbuf: [std.fs.max_path_bytes]u8 = undefined;
    if (std.c.getcwd(&cwdbuf, cwdbuf.len) == null) return null;
    return std.fs.path.resolve(fba.allocator(), &.{ std.mem.sliceTo(&cwdbuf, 0), path }) catch null;
}

/// `Primitive.rb_real_path(path)`: with every symlink followed, or as it is if that
/// can't be done, as for a file built into the binary.
pub fn builtinRealPath(rt: *Runtime, path_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = path_arg.cast(RString).slice();
    if (path.len >= pathbuf.len) return path_arg;
    @memcpy(pathbuf[0..path.len], path);
    pathbuf[path.len] = 0;
    var out: [std.fs.max_path_bytes]u8 = undefined;
    return rt.newString(std.mem.span(std.c.realpath(@ptrCast(&pathbuf), &out) orelse return path_arg));
}

/// A feature that names a path, in the form that `require` gives the path in. Others are
/// returned as they are.
pub fn shortestForm(feature: []const u8, out: *[std.fs.max_path_bytes * 2]u8) []const u8 {
    if (std.mem.startsWith(u8, feature, "~/")) {
        var home_buf: [std.fs.max_path_bytes]u8 = undefined;
        const home = std.c.getenv("HOME") orelse return feature;
        const path = std.fmt.bufPrint(&home_buf, "{s}{s}", .{ std.mem.span(home), feature[1..] }) catch return feature;
        return expand(path, out) orelse feature;
    }
    return if (isPathish(feature)) expand(feature, out) orelse feature else feature;
}

/// Whether requiring `feature`, a `shortestForm`, would load `path`. Allocates nothing,
/// so it can be asked in the middle of a constant lookup.
pub fn isFeature(rt: *const Runtime, feature: []const u8, path: []const u8) bool {
    const stem = for ([_][]const u8{ "", ".rb", ".bundle", ".so" }) |ext| {
        if (!std.mem.endsWith(u8, path, ext)) continue;
        if (std.mem.endsWith(u8, path[0 .. path.len - ext.len], feature)) break path[0 .. path.len - ext.len];
    } else return false;
    if (stem.len == feature.len) return true;
    if (isPathish(feature) or stem[stem.len - feature.len - 1] != '/') return false;

    // The first directory on `$LOAD_PATH` that has it decides.
    const load_path = rt.load_path;
    if (!load_path.isArray()) return false;
    const suffix = path[stem.len - feature.len ..];
    for (load_path.cast(RArray).slice()) |dir| {
        if (!dir.isString()) continue;
        var joined: [std.fs.max_path_bytes]u8 = undefined;
        const candidate = std.fmt.bufPrintSentinel(&joined, "{s}/{s}", .{ dir.cast(RString).slice(), suffix }, 0) catch return false;
        if (std.mem.eql(u8, candidate, path)) return true;
        if (std.c.access(candidate, 0) != 0) continue;
        var real_candidate: [std.fs.max_path_bytes]u8 = undefined;
        var real_path: [std.fs.max_path_bytes]u8 = undefined;
        var path_z: [std.fs.max_path_bytes]u8 = undefined;
        const a = std.c.realpath(candidate, &real_candidate) orelse return false;
        const b = std.c.realpath(std.fmt.bufPrintSentinel(&path_z, "{s}", .{path}, 0) catch return false, &real_path) orelse return false;
        return std.mem.eql(u8, std.mem.span(a), std.mem.span(b));
    }
    return false;
}

/// Whether `feature` is in `$LOADED_FEATURES`. See `isFeature`.
pub fn isLoaded(rt: *const Runtime, feature: []const u8) bool {
    if (!rt.loaded_features.isArray()) return false;
    for (rt.loaded_features.cast(RArray).slice()) |path| {
        if (path.isString() and isFeature(rt, feature, path.cast(RString).slice())) return true;
    }
    return false;
}

/// CRuby's `rb_file_load_ok`: open the candidate and keep it only if it is a regular
/// file, a FIFO or a character device. `O_NONBLOCK` because opening an empty FIFO
/// otherwise waits for a writer.
fn loadable(path_z: [*:0]const u8) bool {
    const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }, @as(c_uint, 0));
    if (fd < 0) return false;
    defer _ = std.c.close(fd);

    const mode = fstatMode(fd) orelse return false;
    return std.c.S.ISREG(mode) or std.c.S.ISFIFO(mode) or std.c.S.ISCHR(mode);
}

/// `fstat`'s `st_mode` for an open fd, or null on error. Zig's `std.c.fstat` is
/// `void` on Linux (glibc inlines `fstat` over `__fxstat`, so there is no symbol
/// to bind), and `std.posix`/`std.fs.File` no longer expose a libc-free fd-stat
/// outside the `Io` object model. So branch: `std.c.fstat` on Darwin/BSD, the
/// `statx` syscall (the only fd-stat `std.os.linux` wraps) on Linux.
fn fstatMode(fd: c_int) ?std.c.mode_t {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var stx: linux.Statx = undefined;
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stx);
            if (linux.errno(rc) != .SUCCESS) return null;
            return stx.mode;
        },
        else => {
            var st: std.c.Stat = undefined;
            if (std.c.fstat(fd, &st) < 0) return null;
            return st.mode;
        },
    }
}

/// A path to resolve against the cwd rather than search for. `~` is not expanded yet.
fn isPathish(feature: []const u8) bool {
    return std.mem.startsWith(u8, feature, "/") or
        std.mem.startsWith(u8, feature, "./") or
        std.mem.startsWith(u8, feature, "../");
}

fn readFile(rt: *Runtime, path_z: [*:0]const u8, path: []const u8) Error![]u8 {
    const fd = std.c.open(path_z, .{ .ACCMODE = .RDONLY }, @as(c_uint, 0));
    if (fd < 0) {
        // CRuby's wording, and the reason `LoadError` sits under `ScriptError`.
        // `LoadError#path` names the file, as it does for a failed `require`.
        const scope = rt.newScope();
        defer scope.release();
        const path_str = scope.holdRef(try rt.newString(path));
        const msg = try std.fmt.allocPrint(rt.mem, "cannot load such file -- {s}", .{path});
        defer rt.mem.free(msg);
        const msg_str = scope.holdRef(try rt.newString(msg));
        return rt.raiseException(try @import("exception.zig").RException.initWithPath(rt, rt.eLoadError, msg_str.get(), path_str.get()));
    }
    defer _ = std.c.close(fd);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(rt.mem);

    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = std.c.read(fd, &chunk, chunk.len);
        if (n < 0) return rt.raisef(rt.eLoadError, "cannot read {s}", .{path});
        if (n == 0) break;
        try buf.appendSlice(rt.mem, chunk[0..@intCast(n)]);
    }
    return buf.toOwnedSlice(rt.mem);
}

const testing = std.testing;
const Process = @import("process.zig").Process;

// This is just for managing temporary files for test.
const Fixture = struct {
    tmp: testing.TmpDir,
    dir: []const u8,

    fn init(mem: std.mem.Allocator) !Fixture {
        const tmp = testing.tmpDir(.{});
        const dir = try std.fmt.allocPrint(mem, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        errdefer mem.free(dir);
        return .{ .tmp = tmp, .dir = dir };
    }

    fn write(self: *Fixture, name: []const u8, body: []const u8) !void {
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = body });
    }

    fn mkdir(self: *Fixture, name: []const u8) !void {
        try self.tmp.dir.createDirPath(testing.io, name);
    }

    fn unreadable(self: *Fixture, name: []const u8) !void {
        const f = try self.tmp.dir.openFile(testing.io, name, .{});
        defer f.close(testing.io);
        try f.setPermissions(testing.io, @fromBackingInt(@intCast(0)));
    }

    /// A Ruby string literal naming `name` inside the fixture dir.
    fn pathLiteral(self: Fixture, mem: std.mem.Allocator, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(mem, "\"{s}/{s}\"", .{ self.dir, name });
    }

    /// `program` with `{[dir]s}` filled in, prefixed by a `$LOAD_PATH` push.
    fn script(self: Fixture, mem: std.mem.Allocator, comptime program: []const u8) ![]u8 {
        return std.fmt.allocPrint(mem, "$LOAD_PATH << \"{[dir]s}\"\n" ++ program, .{ .dir = self.dir });
    }

    fn deinit(self: *Fixture, mem: std.mem.Allocator) void {
        mem.free(self.dir);
        self.tmp.cleanup();
    }
};

test "load runs a file's body, and its definitions outlive the load" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("lib.rb",
        \\class Greeter
        \\  def greet
        \\    7
        \\  end
        \\end
        \\$after_load = 42
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const lib = try fx.pathLiteral(mem, "lib.rb");
    defer mem.free(lib);

    // The class body's ISeq is garbage once `load` returns; the method's is not,
    // because its `RMethod` holds it.
    const src = try std.mem.concat(mem, u8, &.{
        "load(", lib, ")\nGreeter.new.greet + $after_load\n",
    });
    defer mem.free(src);

    try testing.expectEqual(49, (try vm.evalString(mem, src)).toInt());
}

test "InstructionSequence.compile returns an ISeq that eval runs at the top level" {
    const mem = testing.allocator;

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\X = 1
        \\iseq = RubyVM::InstructionSequence.compile("def from_iseq = X + 1; [self.to_s, from_iseq]")
        \\[iseq.class, iseq.eval, RubyVM::InstructionSequence.compile("").eval].inspect
    );
    try testing.expectEqualStrings("[RubyVM::InstructionSequence, [\"main\", 2], nil]", out.cast(RString).slice());
}

test "the loading frame's locals survive the re-entry" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    // Enough work to spill and to allocate, so a load that failed to save the
    // register file would come back with the caller's locals clobbered.
    try fx.write("busy.rb",
        \\x = 0
        \\[1, 2, 3, 4, 5].each { |i| x = x + i }
        \\class Busy
        \\  def v
        \\    "s"
        \\  end
        \\end
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const busy = try fx.pathLiteral(mem, "busy.rb");
    defer mem.free(busy);

    const src = try std.mem.concat(mem, u8, &.{
        "a = 1\nb = 2\nc = 3\nload(", busy, ")\na + b + c\n",
    });
    defer mem.free(src);

    try testing.expectEqual(6, (try vm.evalString(mem, src)).toInt());
}

test "an exception from a loaded file unwinds to the loading frame" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("boom.rb", "raise ArgumentError, \"boom\"\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const boom = try fx.pathLiteral(mem, "boom.rb");
    defer mem.free(boom);

    // Needs a current `self.fp` at the `.invokebuiltin` call: the loaded frame's
    // `prev_fp` is what `VM.unwind` walks back to this `rescue`.
    const src = try std.mem.concat(mem, u8, &.{
        "begin\n  load(", boom, ")\n  1\nrescue ArgumentError\n  2\nend\n",
    });
    defer mem.free(src);

    try testing.expectEqual(2, (try vm.evalString(mem, src)).toInt());
}

test "loading a missing file raises LoadError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const caught = try vm.evalString(mem,
        \\begin
        \\  load("./no/such/file.rb")
        \\  1
        \\rescue LoadError
        \\  2
        \\end
    );
    try testing.expectEqual(2, caught.toInt());
}

test "require runs a feature once, then answers false" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$dep_runs = ($dep_runs || 0) + 1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try fx.script(mem,
        \\first = require("dep")
        \\again = require("dep")
        \\[first, again, $dep_runs]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(0));
    try testing.expectEqual(Value.qfalse, try out.cast(RArray).get(1));
    try testing.expectEqual(1, (try out.cast(RArray).get(2)).toInt());
}

test "one file reached by two names loads once" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$dep_runs = ($dep_runs || 0) + 1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The bare feature, the same feature spelled with its suffix, and a
    // cwd-relative path: canonicalizing before the index lookup collapses all three.
    const src = try fx.script(mem,
        \\require("dep")
        \\require("dep.rb")
        \\require("./{[dir]s}/dep.rb")
        \\[$dep_runs, $LOADED_FEATURES.length]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(1, (try out.cast(RArray).get(0)).toInt());
    try testing.expectEqual(1, (try out.cast(RArray).get(1)).toInt());
}

test "a circular require answers false instead of looping" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("a.rb",
        \\$a_runs = ($a_runs || 0) + 1
        \\require "b"
        \\$a_done = true
        \\
    );
    try fx.write("b.rb",
        \\$b_saw_a = require("a")
        \\$b_saw_features = $LOADED_FEATURES.length
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `a` goes into `LOADING` before its body runs, so `b`'s require of `a` sees it.
    const src = try fx.script(mem,
        \\require "a"
        \\[$a_runs, $b_saw_a, $a_done, $b_saw_features]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(1, (try out.cast(RArray).get(0)).toInt());
    try testing.expectEqual(Value.qfalse, try out.cast(RArray).get(1));
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(2));
    // Nothing has finished loading yet, so neither file is in the array — the
    // in-progress marker lives in `LOADING`, as MRI's does in `loading_tbl`.
    try testing.expectEqual(0, (try out.cast(RArray).get(3)).toInt());
}

test "a require that raises is not remembered as loaded" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("flaky.rb",
        \\$flaky_runs = ($flaky_runs || 0) + 1
        \\raise ArgumentError, "flaky" if $flaky_runs == 1
        \\
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try fx.script(mem,
        \\begin
        \\  require "flaky"
        \\rescue ArgumentError
        \\  $rescued = true
        \\end
        \\[$rescued, require("flaky"), $flaky_runs, $LOADED_FEATURES.length]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(0));
    // The retry runs the body again and succeeds this time.
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(1));
    try testing.expectEqual(2, (try out.cast(RArray).get(2)).toInt());
    // Only the successful load is recorded.
    try testing.expectEqual(1, (try out.cast(RArray).get(3)).toInt());
}

test "requiring a feature that is not on the load path raises LoadError" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const caught = try vm.evalString(mem,
        \\begin
        \\  require "no_such_feature"
        \\  1
        \\rescue LoadError
        \\  2
        \\end
    );
    try testing.expectEqual(2, caught.toInt());
}

test "a require candidate the file system cannot load is skipped" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    // A directory with the feature's name, sitting where the file would be looked for.
    try fx.mkdir("pkg/dep");
    try fx.write("pkg/dep.rb", "$from = :rb\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `pkg/dep` resolves as a name and opens as a directory. Answering it would both
    // load nothing and hide the file beside it.
    const src = try fx.script(mem,
        \\require "pkg/dep"
        \\$from
    );
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":rb"), try vm.evalString(mem, src));
}

test "a directory earlier on the load path does not end the search" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.mkdir("dep");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("dep.rb", "$from = :second\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\$LOAD_PATH << "{s}"
        \\$LOAD_PATH << "{s}"
        \\require "dep"
        \\$from
    , .{ fx.dir, fx2.dir });
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":second"), try vm.evalString(mem, src));
}

test "load searches $LOAD_PATH for a relative name as given, and a directory there does not end the search" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.mkdir("foo");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("foo", "$ok = :ok\n");
    try fx2.write("foo.rb", "$ok = :wrong_file\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\$LOAD_PATH.replace(["{s}", "{s}"])
        \\load "foo"
        \\$ok
    , .{ fx.dir, fx2.dir });
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":ok"), try vm.evalString(mem, src));
}

test "$: and $-I are $LOAD_PATH, and $\" is $LOADED_FEATURES" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const out = try vm.evalString(mem,
        \\$: << "x"
        \\[$:.equal?($LOAD_PATH), $-I.equal?($LOAD_PATH), $".equal?($LOADED_FEATURES), $LOAD_PATH.last, defined?($:), defined?($")].inspect
    );
    try testing.expectEqualStrings(
        \\[true, true, true, "x", "global-variable", "global-variable"]
    , out.cast(RString).slice());
}

test "two threads requiring the same feature at once both see it loaded once" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("shared.rb",
        \\Thread.pass
        \\$loads += 1
        \\module Shared; end
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const prefix = try std.fmt.allocPrint(mem, "$LOAD_PATH << \"{s}\"\n", .{fx.dir});
    defer mem.free(prefix);
    const src = try std.mem.concat(mem, u8, &.{
        prefix,
        \\$loads = 0
        \\vs = (1..2).map { Thread.start { require "shared"; Shared } }.map(&:value)
        \\[vs[0] == Shared, vs[1] == Shared, $loads].inspect
    });
    defer mem.free(src);
    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[true, true, 1]", out.cast(RString).slice());
}

test "an unreadable candidate is skipped too" {
    // Root opens it anyway, so there is nothing to observe.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$from = :unreadable\n");
    try fx.unreadable("dep.rb");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("dep.rb", "$from = :second\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Whether a name resolves and whether this process can read it are different
    // questions, and `require` asks the second one.
    const src = try std.fmt.allocPrint(mem,
        \\$LOAD_PATH << "{s}"
        \\$LOAD_PATH << "{s}"
        \\require "dep"
        \\$from
    , .{ fx.dir, fx2.dir });
    defer mem.free(src);
    try testing.expectEqual(try vm.evalString(mem, ":second"), try vm.evalString(mem, src));
}

test "the feature's extension picks the file to look for" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("plain", "$from = :extensionless\n");
    try fx.write("conf.json", "$from = :bare\n");
    try fx.write("conf.json.rb", "$from = :json_rb\n");
    try fx.write("dep.rb", "$from = :rb\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Only `.rb` names a file outright. Every other feature — no extension, or one
    // Ruby does not know — is a name to append `.rb` to, so a file sitting under the
    // bare name is not what `require` answers.
    for ([_]struct { feature: []const u8, want: []const u8 }{
        .{ .feature = "dep", .want = ":rb" },
        .{ .feature = "dep.rb", .want = ":rb" },
        .{ .feature = "conf.json", .want = ":json_rb" },
    }) |c| {
        const src = try std.fmt.allocPrint(mem,
            \\$LOAD_PATH << "{s}"
            \\require "{s}"
            \\$from
        , .{ fx.dir, c.feature });
        defer mem.free(src);
        try testing.expectEqual(try vm.evalString(mem, c.want), try vm.evalString(mem, src));
    }

    // A file named `plain` is not a feature at all.
    const src = try fx.script(mem,
        \\begin
        \\  require "plain"
        \\rescue LoadError => e
        \\  e.message
        \\end
    );
    defer mem.free(src);
    const msg = try vm.evalString(mem, src);
    try testing.expectEqualStrings("cannot load such file -- plain", msg.cast(RString).slice());
}

test "$LOADED_FEATURES records a canonical absolute path" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try fx.script(mem,
        \\require "dep"
        \\$LOADED_FEATURES[0]
    );
    defer mem.free(src);

    const entry = try vm.evalString(mem, src);
    const path = entry.cast(RString).slice();
    try testing.expect(std.mem.startsWith(u8, path, "/"));
    try testing.expect(std.mem.endsWith(u8, path, "/dep.rb"));
}

test "deleting a $LOADED_FEATURES entry makes the next require re-run the file" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("dep.rb", "$dep_runs = ($dep_runs || 0) + 1\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // The array is the authority, not a cache of one, so dropping the entry is
    // enough to make the feature loadable again — as in MRI.
    const src = try fx.script(mem,
        \\require "dep"
        \\$LOADED_FEATURES.delete($LOADED_FEATURES[0])
        \\again = require("dep")
        \\[again, $dep_runs, $LOADED_FEATURES.length]
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqual(Value.qtrue, try out.cast(RArray).get(0));
    try testing.expectEqual(2, (try out.cast(RArray).get(1)).toInt());
    try testing.expectEqual(1, (try out.cast(RArray).get(2)).toInt());
}

test "-I splits on colons, drops empty segments, and require finds each directory" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("one.rb", "$one = 1\n");

    var fx2 = try Fixture.init(mem);
    defer fx2.deinit(mem);
    try fx2.write("two.rb", "$two = 2\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // Doubled and trailing separators are the interesting part: Ruby drops them
    // rather than putting "" on the path.
    const spec = try std.fmt.allocPrint(mem, "{s}::{s}:", .{ fx.dir, fx2.dir });
    defer mem.free(spec);
    try vm.pushIncludePath(spec);

    const load_path = try vm.globalGet("$LOAD_PATH");
    try testing.expectEqual(2, load_path.cast(RArray).len());

    // The fixture dirs are relative, so this also pins that they were expanded —
    // which is what makes a `-I` entry survive the program changing directory.
    for (0..2) |i| {
        const entry = (try load_path.cast(RArray).get(@intCast(i))).cast(RString).slice();
        try testing.expect(std.fs.path.isAbsolute(entry));
    }

    try testing.expectEqual(3, (try vm.evalString(mem,
        \\require "one"
        \\require "two"
        \\$one + $two
    )).toInt());
}

test "-I keeps a ./ entry exactly as written, and only that" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    // `expand_include_path` short-circuits on a `./` prefix and normalizes nothing,
    // so the `..` stays in. Anything else resolves against the cwd.
    try vm.pushIncludePath("./a/../b:c/../d");

    const load_path = try vm.globalGet("$LOAD_PATH");
    try testing.expectEqual(2, load_path.cast(RArray).len());
    try testing.expectEqualStrings("./a/../b", (try load_path.cast(RArray).get(0)).cast(RString).slice());

    const resolved = (try load_path.cast(RArray).get(1)).cast(RString).slice();
    try testing.expect(std.fs.path.isAbsolute(resolved));
    try testing.expect(std.mem.endsWith(u8, resolved, "/d"));
}

test "Process.require and Process.requireRescue load features or capture exceptions" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("req_test.rb", "$req_val = 42\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try vm.pushIncludePath(fx.dir);

    const res = try vm.require("req_test");
    try testing.expectEqual(Value.qtrue, res);

    const val = try vm.evalString(mem, "$req_val");
    try testing.expectEqual(42, val.toInt());

    const Rescue = struct {
        fn capture(rt: *Runtime, exc: Value, data: Value) Error!Value {
            _ = rt;
            _ = data;
            return exc;
        }
    };

    const exc = try vm.requireRescue("non_existent_file_abc", Rescue.capture, Value.qnil);
    try testing.expect(exc.isHeapObject());
}

test "required and loaded files label their top level as <top (required)>" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("req_bt.rb",
        \\$req_exc = begin; raise "boom"; rescue => e; e.backtrace.first; end
        \\$req_loc = caller_locations(0, 2).map { |l| [l.label, l.base_label] }
        \\[1].each { $req_blk = caller_locations(0, 1).first.label }
    );

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try vm.pushIncludePath(fx.dir);

    const out = try vm.evalString(mem,
        \\require "req_bt"
        \\r1 = [$req_exc.end_with?(":in '<top (required)>'"), $req_loc, $req_blk]
        \\load $LOADED_FEATURES.last
        \\r2 = [$req_exc.end_with?(":in '<top (required)>'"), $req_loc, $req_blk]
        \\[r1, r2].inspect
    );
    try testing.expectEqualStrings(
        \\[[true, [["<top (required)>", "<top (required)>"], ["Kernel#require", "require"]], "block in <top (required)>"], [true, [["<top (required)>", "<top (required)>"], ["Kernel#load", "load"]], "block in <top (required)>"]]
    , out.cast(RString).slice());
}

test "require_relative uses an absolute path as given" {
    const mem = testing.allocator;

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("abs_dep.rb", "$abs_dep = :loaded\n");
    try fx.write("abs_caller.rb", "require_relative File.expand_path(\"abs_dep\", $abs_dir)\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);
    try vm.pushIncludePath(fx.dir);

    const src = try fx.script(mem,
        \\$abs_dir = File.expand_path("{[dir]s}")
        \\require "abs_caller"
        \\$abs_dep.inspect
    );
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings(":loaded", out.cast(RString).slice());
}

test "File.expand_path keeps the encoding of the path, or of dir for a relative one" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\bad = begin; File.expand_path("\u00e9".b, "/\u00e9"); rescue Encoding::CompatibilityError => e; e.message; end
        \\[File.absolute_path("a".b), File.expand_path("a", "/x".b), File.expand_path("a".b, "/x"), File.expand_path("/a".b, "/x")].map(&:encoding).push(bad).inspect
    );
    try testing.expectEqualStrings("[#<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:BINARY (ASCII-8BIT)>, #<Encoding:UTF-8>, #<Encoding:BINARY (ASCII-8BIT)>, \"incompatible character encodings: UTF-8 and BINARY (ASCII-8BIT)\"]", v.cast(RString).slice());
}

test "embedded non-builtin archive supports $LOAD_PATH, require_relative, __dir__, and shadowing" {
    const mem = testing.allocator;
    const function_mod = @import("frontend/function.zig");
    const lir = @import("backends/vm/lir.zig");

    var fx = try Fixture.init(mem);
    defer fx.deinit(mem);
    try fx.write("shadowed.rb", "$shadowed = :disk\n");

    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    var arena = std.heap.ArenaAllocator.init(mem);
    defer arena.deinit();
    const alloc = arena.allocator();

    const files = [_]struct { path: []const u8, src: []const u8 }{
        .{ .path = "/emb/a.rb", .src = "require_relative 'sub/b'; $emb_dirs << __dir__" },
        .{ .path = "/emb/c.rb", .src = "$emb_dirs << __dir__" },
        .{ .path = "/emb/shadowed.rb", .src = "$shadowed = :embedded" },
        .{ .path = "/emb/sub/b.rb", .src = "require_relative '../c'; $emb_dirs << __dir__" },
    };

    const lz4 = @import("lz4.zig");
    const comp = try alloc.create(lz4.Compressor);
    var blob: std.ArrayList(u8) = .empty;
    var entries: [files.len]embedded.Entry = undefined;
    for (files, 0..) |f, i| {
        const off = blob.items.len;
        const func = try function_mod.compileScope(alloc, f.path, f.src);
        const enc = try vm_interp.compileISeq(alloc, func, lir.num_regs);
        const raw = try iseq_binary.dump(alloc, &.{enc});
        const compressed = try comp.compress(alloc, raw);
        try blob.appendSlice(alloc, compressed);
        entries[i] = .{ .path = f.path, .offset = off, .len = compressed.len, .raw_len = raw.len };
    }

    const prev = vm.shared.embedded;
    vm.shared.embedded = .{ .blob = blob.items, .entries = &entries };
    defer vm.shared.embedded = prev;

    const src = try std.fmt.allocPrint(mem,
        \\$emb_dirs = []
        \\$LOAD_PATH.unshift "/emb"
        \\$LOAD_PATH.unshift "{s}"
        \\r1 = require "a"
        \\r2 = require "a"
        \\require "shadowed"
        \\[r1, r2, $emb_dirs, $shadowed].inspect
    , .{fx.dir});
    defer mem.free(src);

    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings(
        \\[true, false, ["/emb", "/emb/sub", "/emb"], :disk]
    , out.cast(RString).slice());
}
