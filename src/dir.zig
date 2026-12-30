const std = @import("std");
const runtime = @import("runtime.zig");
const Runtime = runtime.Runtime;
const Error = runtime.Error;
const Value = @import("value.zig").Value;
const RString = @import("string.zig").RString;
const RArray = @import("array.zig").RArray;
const errno = @import("errno.zig");
const io = @import("io.zig");
const RData = @import("data.zig").RData;
const DataType = @import("data.zig").DataType;
const Job = @import("blocking.zig").Job;

// std.c has no chroot; std.os.linux.chroot is Linux-only.
extern "c" fn chroot(path: [*:0]const u8) c_int;

pub const FNM_NOESCAPE = 0x01;
pub const FNM_PATHNAME = 0x02;
pub const FNM_DOTMATCH = 0x04;
pub const FNM_CASEFOLD = 0x08;

pub fn builtinDirMkdir(rt: *Runtime, path_arg: Value, mode_arg: Value) Error!Value {
    if (!mode_arg.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(mode_arg)});
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, path_arg, &pathbuf);
    const mode: std.c.mode_t = @truncate(@as(u64, @bitCast(mode_arg.toInt())));
    const r = try io.syscallBlocking(rt, std.c.mkdir, .{ @ptrCast(&pathbuf), mode });
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "mkdir", path);
    return Value.fromInt(0);
}

pub fn builtinDirRmdir(rt: *Runtime, path_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, path_arg, &pathbuf);
    const r = try io.syscallBlocking(rt, std.c.rmdir, .{@ptrCast(&pathbuf)});
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "rmdir", path);
    return Value.fromInt(0);
}

fn fdArg(rt: *Runtime, v: Value) Error!std.c.fd_t {
    const n = v.toInt();
    return std.math.cast(std.c.fd_t, n) orelse
        rt.raisef(rt.eRangeError, "integer {d} too {s} to convert to 'int'", .{ n, if (n < 0) "small" else "big" });
}

/// `Primitive.rb_dir_chdir(path_or_fd)`: an Integer goes through fchdir.
pub fn builtinDirChdir(rt: *Runtime, target: Value) Error!Value {
    if (target.isFixnum()) {
        const r = try io.syscallBlocking(rt, std.c.fchdir, .{try fdArg(rt, target)});
        if (r.err != .SUCCESS) return errno.raise(rt, r.err, null, "fchdir");
        return Value.fromInt(0);
    }
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, target, &pathbuf);
    const r = try io.syscallBlocking(rt, std.c.chdir, .{@ptrCast(&pathbuf)});
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "chdir", path);
    return Value.fromInt(0);
}

pub fn builtinDirChroot(rt: *Runtime, path_arg: Value) Error!Value {
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, path_arg, &pathbuf);
    const r = try io.syscallBlocking(rt, chroot, .{@ptrCast(&pathbuf)});
    if (r.err != .SUCCESS) return errno.raise(rt, r.err, "chroot", path);
    return Value.fromInt(0);
}

// A Dir owns its descriptor as its payload, `fd + 1` so fd 0 isn't null, and the
// collector closes it if the Dir dies open.
const dir_type: DataType = .{ .name = "dir", .free = freeDir };

fn freeDir(data: *anyopaque) callconv(.c) void {
    _ = std.c.close(@intCast(@intFromPtr(data) - 1));
}

fn allocate(rt: *Runtime, class: Value) Error!Value {
    return RData.init(rt, class, &dir_type, null);
}

pub fn initialize_class(rt: *Runtime) !void {
    try rt.defineAllocFunc(rt.cDir, allocate);
}

/// Gives `d` the descriptor `fd`, closing one it already owned.
fn own(d: *RData, fd: std.c.fd_t) void {
    if (d.data) |old| freeDir(old);
    d.data = @ptrFromInt(@as(usize, @intCast(fd)) + 1);
}

fn dirData(rt: *Runtime, dir: Value) Error!*RData {
    if (!dir.isData() or dir.cast(RData).dtype != &dir_type) return rt.raisef(rt.eTypeError, "wrong argument type {s} (expected Dir)", .{rt.nameOfClassOf(dir)});
    return dir.cast(RData);
}

/// `Primitive.rb_dir_open(dir, path_or_fd)`: opens a close-on-exec descriptor for
/// `path`, or adopts `fd`, as `dir`'s own. Returns the fd.
pub fn builtinDirOpen(rt: *Runtime, dir_arg: Value, target: Value) Error!Value {
    _ = try dirData(rt, dir_arg);
    const scope = rt.newScope();
    defer scope.release();
    const dir = scope.holdRef(dir_arg);
    if (target.isFixnum()) {
        // Checked before adopting: a Dir that failed would otherwise close the
        // caller's descriptor when collected.
        const fd = try fdArg(rt, target);
        var st: io.Stat = undefined;
        const e = try io.statBlocking(rt, .{ .fd = fd }, &st);
        if (e != .SUCCESS) return errno.raise(rt, e, null, "fdopendir");
        if (st.mode & std.c.S.IFMT != std.c.S.IFDIR) return errno.raise(rt, .NOTDIR, null, "fdopendir");
        own(dir.get().cast(RData), fd);
        return target;
    }
    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try io.cPath(rt, target, &pathbuf);
    var attempt: u8 = 0;
    while (true) {
        const r = try io.syscallBlocking(rt, io.open, .{ @ptrCast(&pathbuf), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0 });
        if ((r.err == .MFILE or r.err == .NFILE) and attempt < 3) {
            attempt += 1;
            rt.gcForFd();
            continue;
        }
        if (r.err != .SUCCESS) return errno.raise(rt, r.err, "dir_initialize", path);
        const fd: std.c.fd_t = @intCast(r.rc);
        own(dir.get().cast(RData), fd);
        return Value.fromInt(fd);
    }
}

/// `Primitive.rb_dir_close(dir)`: closes `dir`'s descriptor, if it still has one.
pub fn builtinDirClose(rt: *Runtime, dir: Value) Error!Value {
    const d = try dirData(rt, dir);
    const payload = d.data orelse return Value.qnil;
    d.data = null;
    const rc = std.c.close(@intCast(@intFromPtr(payload) - 1));
    if (rc != 0) return errno.raise(rt, std.c.errno(rc), null, "closedir");
    return Value.qnil;
}

/// `Primitive.rb_dir_entries(path_or_fd, quiet, types)`: the names in a directory,
/// sorted, or with `types` `[name, type]` pairs. `quiet` returns nil instead of raising.
pub fn builtinDirEntries(rt: *Runtime, target: Value, quiet: Value, types: Value) Error!Value {
    if (!target.isFixnum() and !target.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(target)});

    var pathbuf: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (target.isString()) try io.cPath(rt, target, &pathbuf) else "";
    const fd = if (target.isString()) null else try fdArg(rt, target);
    var job: EntriesJob = undefined;
    while (true) {
        job = .{ .io = rt.io, .path = path, .fd = fd };
        try rt.checkThreadInterrupt(true);
        rt.scheduler.runBlocking(&job.job);
        if (job.err != .INTR) break;
        job.deinit();
        try rt.checkInterruptsBlocking();
    }
    defer job.deinit();
    if (job.err != .SUCCESS) {
        if (quiet.isTruthy()) return Value.qnil;
        return errno.raise(rt, job.err, "dir_initialize", path);
    }
    const names = &job.names;

    std.mem.sort(Name, names.items, {}, struct {
        fn lessThan(_: void, a: Name, b: Name) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lessThan);

    const scope = rt.newScope();
    defer scope.release();
    const out = scope.holdRef(try RArray.init(rt, names.items.len, rt.cArray));
    for (names.items) |n| {
        if (types.isTruthy()) {
            if (std.mem.eql(u8, n.name, ".") or std.mem.eql(u8, n.name, "..")) continue;
            const sym_id = try rt.intern(kindName(n.kind));
            const inner = rt.newScope();
            defer inner.release();
            const pair = inner.holdRef(try RArray.init(rt, 2, rt.cArray));
            const str = try rt.newString(n.name);
            try pair.get().cast(RArray).push(rt, str);
            try pair.get().cast(RArray).push(rt, rt.id2sym(sym_id));
            try out.get().cast(RArray).push(rt, pair.get());
        } else {
            const str = try rt.newString(n.name);
            try out.get().cast(RArray).push(rt, str);
        }
    }
    return out.get();
}

const Name = struct { name: []u8, kind: std.Io.File.Kind };

/// Reads a directory on a worker, since a slow or network mount can block. Names are
/// allocated with the C allocator because the worker isn't the Ruby thread.
const EntriesJob = struct {
    job: Job = .{ .run = run },
    io: std.Io,
    path: []const u8,
    fd: ?std.c.fd_t,
    names: std.ArrayList(Name) = .empty,
    err: std.c.E = .INTR,

    fn run(j: *Job) void {
        const self: *EntriesJob = @fieldParentPtr("job", j);
        self.err = self.read(j);
    }

    fn read(self: *EntriesJob, j: *Job) std.c.E {
        self.add(".", .directory) catch return .NOMEM;
        self.add("..", .directory) catch return .NOMEM;
        var dir: std.Io.Dir = if (self.fd) |fd| .{ .handle = fd } else std.Io.Dir.cwd().openDir(self.io, self.path, .{ .iterate = true }) catch |err| {
            return if (j.isInterrupted()) .INTR else openErrno(err);
        };
        defer if (self.fd == null) dir.close(self.io);
        var it = dir.iterate();
        while (true) {
            if (j.isInterrupted()) return .INTR;
            const next = it.next(self.io) catch |err| return switch (err) {
                error.AccessDenied => .ACCES,
                error.PermissionDenied => .PERM,
                error.SystemResources => .NOMEM,
                else => .IO,
            };
            const entry = next orelse return .SUCCESS;
            self.add(entry.name, entry.kind) catch return .NOMEM;
        }
    }

    fn add(self: *EntriesJob, name: []const u8, kind: std.Io.File.Kind) !void {
        const copy = try std.heap.c_allocator.dupe(u8, name);
        errdefer std.heap.c_allocator.free(copy);
        try self.names.append(std.heap.c_allocator, .{ .name = copy, .kind = kind });
    }

    fn deinit(self: *EntriesJob) void {
        for (self.names.items) |n| std.heap.c_allocator.free(n.name);
        self.names.deinit(std.heap.c_allocator);
    }
};

fn kindName(kind: std.Io.File.Kind) []const u8 {
    return switch (kind) {
        .block_device => "blockSpecial",
        .character_device => "characterSpecial",
        .directory => "directory",
        .named_pipe => "fifo",
        .sym_link => "link",
        .file => "file",
        .unix_domain_socket => "socket",
        else => "unknown",
    };
}

fn openErrno(err: std.Io.Dir.OpenError) std.c.E {
    return switch (err) {
        error.FileNotFound => .NOENT,
        error.NotDir => .NOTDIR,
        error.AccessDenied => .ACCES,
        error.PermissionDenied => .PERM,
        error.SymLinkLoop => .LOOP,
        error.ProcessFdQuotaExceeded => .MFILE,
        error.SystemFdQuotaExceeded => .NFILE,
        error.NameTooLong => .NAMETOOLONG,
        error.NoDevice => .NODEV,
        error.SystemResources => .NOMEM,
        else => .IO,
    };
}

/// `Primitive.rb_file_fnmatch(pattern, path, flags)`. Braces are the caller's to expand.
pub fn builtinFileFnmatch(rt: *Runtime, pattern: Value, path: Value, flags: Value) Error!Value {
    if (!pattern.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(pattern)});
    if (!path.isString()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into String", .{rt.nameOfClassOf(path)});
    if (!flags.isFixnum()) return rt.raisef(rt.eTypeError, "no implicit conversion of {s} into Integer", .{rt.nameOfClassOf(flags)});
    const f: u32 = @truncate(@as(u64, @bitCast(flags.toInt())));
    return Value.fromBool(fnmatch(pattern.cast(RString).slice(), path.cast(RString).slice(), f));
}

const Cursor = struct {
    s: []const u8,
    i: usize = 0,

    fn at(self: Cursor, off: usize) u8 {
        const j = self.i + off;
        return if (j < self.s.len) self.s[j] else 0;
    }

    fn atEnd(self: Cursor) bool {
        return self.i >= self.s.len;
    }

    /// The byte length of the UTF-8 character here, or 1 for an invalid lead byte.
    fn charLen(self: Cursor) usize {
        if (self.atEnd()) return 0;
        const n = std.unicode.utf8ByteSequenceLength(self.s[self.i]) catch return 1;
        return @min(n, self.s.len - self.i);
    }

    fn codepoint(self: Cursor) u32 {
        const n = self.charLen();
        if (n == 0) return 0;
        return std.unicode.utf8Decode(self.s[self.i..][0..n]) catch self.s[self.i];
    }

    fn advance(self: *Cursor) void {
        self.i += self.charLen();
    }
};

fn upper(c: u32, nocase: bool) u32 {
    return if (nocase and c < 128) std.ascii.toUpper(@intCast(c)) else c;
}

/// Matches `[...]` at `p` (just past the `[`) against the character at `s`, returning
/// the pattern position past the `]`, or null on no match or an unclosed bracket.
fn bracket(p_in: Cursor, s: Cursor, flags: u32) ?usize {
    const nocase = flags & FNM_CASEFOLD != 0;
    const escape = flags & FNM_NOESCAPE == 0;
    var p = p_in;
    var ok = false;
    var not = false;
    if (p.atEnd()) return null;
    if (p.at(0) == '!' or p.at(0) == '^') {
        not = true;
        p.i += 1;
    }
    const subject = s.s[s.i..][0..s.charLen()];
    const c1 = upper(s.codepoint(), nocase);
    while (p.at(0) != ']') {
        var t1 = p;
        if (escape and t1.at(0) == '\\') t1.i += 1;
        if (t1.atEnd()) return null;
        const r1 = t1.charLen();
        p.i = t1.i + r1;
        if (p.atEnd()) return null;
        if (p.at(0) == '-' and p.at(1) != ']') {
            var t2 = p;
            t2.i += 1;
            if (escape and t2.at(0) == '\\') t2.i += 1;
            if (t2.atEnd()) return null;
            p.i = t2.i + t2.charLen();
            if (ok) continue;
            if (std.mem.eql(u8, t1.s[t1.i..][0..r1], subject) or std.mem.eql(u8, t2.s[t2.i..][0..t2.charLen()], subject)) {
                ok = true;
                continue;
            }
            if (c1 < upper(t1.codepoint(), nocase)) continue;
            if (c1 > upper(t2.codepoint(), nocase)) continue;
        } else {
            if (ok) continue;
            if (std.mem.eql(u8, t1.s[t1.i..][0..r1], subject)) {
                ok = true;
                continue;
            }
            if (!nocase or c1 != upper(t1.codepoint(), true)) continue;
        }
        ok = true;
    }
    return if (ok == not) null else p.i + 1;
}

/// One path component's worth of matching; under `FNM_PATHNAME` a `/` ends both.
fn matchSegment(p: *Cursor, s: *Cursor, flags: u32) bool {
    const period = flags & FNM_DOTMATCH == 0;
    const pathname = flags & FNM_PATHNAME != 0;
    const escape = flags & FNM_NOESCAPE == 0;
    const nocase = flags & FNM_CASEFOLD != 0;

    const isEnd = struct {
        fn f(c: Cursor, pn: bool) bool {
            return c.atEnd() or (pn and c.at(0) == '/');
        }
    }.f;
    const unescape = struct {
        fn f(c: Cursor, esc: bool) Cursor {
            var u = c;
            if (esc and u.at(0) == '\\') u.i += 1;
            return u;
        }
    }.f;

    var ptmp: ?usize = null;
    var stmp: ?usize = null;

    if (period and s.at(0) == '.' and unescape(p.*, escape).at(0) != '.') return false;

    while (true) {
        switch (p.at(0)) {
            '*' => {
                while (p.at(0) == '*') p.i += 1;
                if (isEnd(unescape(p.*, escape), pathname)) {
                    p.* = unescape(p.*, escape);
                    return true;
                }
                if (isEnd(s.*, pathname)) return false;
                ptmp = p.i;
                stmp = s.i;
                continue;
            },
            '?' => {
                if (isEnd(s.*, pathname)) return false;
                p.i += 1;
                s.advance();
                continue;
            },
            '[' => blk: {
                if (isEnd(s.*, pathname)) return false;
                var after = p.*;
                after.i += 1;
                if (bracket(after, s.*, flags)) |next| {
                    p.i = next;
                    s.advance();
                    continue;
                }
                break :blk;
            },
            else => {},
        }
        ordinary: {
            if (p.at(0) == '[') break :ordinary;
            p.* = unescape(p.*, escape);
            if (isEnd(s.*, pathname)) return isEnd(p.*, pathname);
            if (isEnd(p.*, pathname)) break :ordinary;
            const r = p.charLen();
            if (r <= s.s.len - s.i and std.mem.eql(u8, p.s[p.i..][0..r], s.s[s.i..][0..r])) {
                p.i += r;
                s.i += r;
                continue;
            }
            if (!nocase) break :ordinary;
            if (upper(p.codepoint(), true) != upper(s.codepoint(), true)) break :ordinary;
            p.i += r;
            s.advance();
            continue;
        }
        // Failed here: let the last `*` swallow one more character.
        if (ptmp != null and stmp != null) {
            p.i = ptmp.?;
            var st = Cursor{ .s = s.s, .i = stmp.? };
            st.advance();
            stmp = st.i;
            s.i = st.i;
            continue;
        }
        return false;
    }
}

pub fn fnmatch(pattern: []const u8, string: []const u8, flags: u32) bool {
    var p = Cursor{ .s = pattern };
    var s = Cursor{ .s = string };
    if (flags & FNM_PATHNAME == 0) return matchSegment(&p, &s, flags);

    const period = flags & FNM_DOTMATCH == 0;
    var ptmp: ?usize = null;
    var stmp: ?usize = null;
    while (true) {
        if (p.at(0) == '*' and p.at(1) == '*' and p.at(2) == '/') {
            while (p.at(0) == '*' and p.at(1) == '*' and p.at(2) == '/') p.i += 3;
            ptmp = p.i;
            stmp = s.i;
        }
        if (matchSegment(&p, &s, flags)) {
            while (!s.atEnd() and s.at(0) != '/') s.advance();
            if (!p.atEnd() and !s.atEnd()) {
                p.i += 1;
                s.i += 1;
                continue;
            }
            if (p.atEnd() and s.atEnd()) return true;
        }
        // Failed: let the last `**/` take one more directory.
        if (ptmp != null and stmp != null) {
            var st = Cursor{ .s = string, .i = stmp.? };
            if (!(period and st.at(0) == '.')) {
                while (!st.atEnd() and st.at(0) != '/') st.advance();
                if (!st.atEnd()) {
                    p.i = ptmp.?;
                    st.i += 1;
                    stmp = st.i;
                    s.i = st.i;
                    continue;
                }
            }
        }
        return false;
    }
}

const testing = std.testing;
const Process = @import("process.zig").Process;
const Scratch = @import("io.zig").Scratch;

test "fnmatch: wildcards, brackets, escapes, and a leading dot" {
    const cases = [_]struct { []const u8, []const u8, u32, bool }{
        .{ "*.c", "a.c", 0, true },
        .{ "*", ".x", 0, false },
        .{ "*", ".x", FNM_DOTMATCH, true },
        .{ ".*", ".x", 0, true },
        .{ "?x", ".x", 0, false },
        .{ "*", "a/b", 0, true },
        .{ "*", "a/b", FNM_PATHNAME, false },
        .{ "a?b", "a/b", FNM_PATHNAME, false },
        .{ "**/b", "a/x/b", FNM_PATHNAME, true },
        .{ "**/b", "b", FNM_PATHNAME, true },
        .{ "**/b", ".a/b", FNM_PATHNAME, false },
        .{ "*/b", "a/.b", FNM_PATHNAME, false },
        .{ "a*b*c", "aXbYbc", 0, true },
        .{ "[a-c]", "b", 0, true },
        .{ "[!a]", "b", 0, true },
        .{ "[^a]", "a", 0, false },
        .{ "[a-]", "-", 0, true },
        .{ "[]", "]", 0, false },
        .{ "A", "a", FNM_CASEFOLD, true },
        .{ "A", "a", 0, false },
        .{ "\\*", "*", 0, true },
        .{ "\\*", "\\*", FNM_NOESCAPE, true },
        .{ "?", "é", 0, true },
        .{ "é?", "éx", 0, true },
    };
    for (cases) |c| {
        testing.expectEqual(c[3], fnmatch(c[0], c[1], c[2])) catch |err| {
            std.debug.print("fnmatch({s}, {s}, {d})\n", .{ c[0], c[1], c[2] });
            return err;
        };
    }
}

test "File.fnmatch expands braces only under FNM_EXTGLOB" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[File.fnmatch("{a,b}", "a"), File.fnmatch("{a,b}", "a", File::FNM_EXTGLOB),
        \\ File.fnmatch?("{a,b}{c,d}", "bd", File::FNM_EXTGLOB), File.fnmatch("*", "a/b", File::FNM_PATHNAME)].inspect
    );
    try testing.expectEqualStrings("[false, true, true, false]", v.cast(RString).slice());
}

test "NULL and the FNM flags live in File::Constants, so IO sees them too" {
    const mem = testing.allocator;
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const v = try vm.evalString(mem,
        \\[IO::NULL, IO::FNM_CASEFOLD, File.const_defined?(:NULL, false),
        \\ File::Constants.const_defined?(:FNM_SYSCASE, false)].inspect
    );
    try testing.expectEqualStrings("[\"/dev/null\", 8, false, true]", v.cast(RString).slice());
}

fn globTree(mem: std.mem.Allocator) !Scratch {
    var scratch = try Scratch.init(mem);
    errdefer scratch.deinit();
    for ([_][]const u8{ "sub/deep", "sub/.hdir", "other" }) |d| try scratch.makeDir(d);
    for ([_][]const u8{ "a.c", "b.c", "c.h", ".hid.c", "sub/d.c", "sub/e.h", "sub/deep/f.c", "sub/.hdir/g.c", "other/h.c", "x[1].c" }) |f| try scratch.write(f, "");
    try scratch.symlink("sub", "link");
    try scratch.symlink("nowhere", "dangle");
    return scratch;
}

fn expectGlob(vm: *Process, mem: std.mem.Allocator, scratch: Scratch, want: []const u8, comptime src: []const u8) !void {
    const base = try std.fmt.allocPrint(mem, "base = \"{s}\"\n", .{scratch.root});
    defer mem.free(base);
    const code = try std.mem.concat(mem, u8, &.{ base, src });
    defer mem.free(code);
    try testing.expectEqualStrings(want, (try vm.evalString(mem, code)).cast(RString).slice());
}

test "Dir.glob matches each component and returns the matches sorted" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[["a.c", "b.c", "c.h", "dangle", "link", "other", "sub", "x[1].c"], ["a.c", "b.c", "x[1].c", "c.h"], ["sub/d.c", "sub/deep", "sub/e.h"], ["link/d.c", "other/h.c", "sub/d.c"], ["link/", "other/", "sub/"], ["x[1].c"], [], ["dangle"], ["sub/"]]
    ,
        \\[Dir.glob("*", base: base), Dir.glob("*.{c,h}", base: base), Dir.glob("sub/*", base: base),
        \\ Dir.glob("*/*.c", base: base), Dir.glob("*/", base: base), Dir.glob("x\\[1\\].c", base: base),
        \\ Dir.glob("x[1].c", base: base), Dir.glob("dangle", base: base), Dir.glob("sub/", base: base)].inspect
    );
}

test "Dir.glob's ** descends real directories only, and dotfiles only under FNM_DOTMATCH" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[["a.c", "b.c", "other/h.c", "sub/d.c", "sub/deep/f.c", "x[1].c"], ["/", "other/", "sub/", "sub/deep/"], [".", ".hid.c"], [".hid.c", "sub/.hdir"], [".hid.c", "a.c", "b.c", "other/h.c", "sub/.hdir/g.c", "sub/d.c", "sub/deep/f.c", "x[1].c"], ["sub/d.c", "sub/deep", "sub/e.h"]]
    ,
        \\[Dir.glob("**/*.c", base: base), Dir.glob("**/", base: base), Dir.glob(".*", base: base),
        \\ Dir.glob("**/.*", base: base), Dir.glob("**/*.c", File::FNM_DOTMATCH, base: base), Dir.glob("sub/**", base: base)].inspect
    );
}

test "Dir[] takes several patterns, and Dir.glob an Array of them or a block" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[["c.h", "sub/e.h"], ["c.h", "sub/e.h"], nil, ["c.h"], [], "nul-separated glob pattern is deprecated"]
    ,
        \\seen = []
        \\r = Dir.glob("*.h", base: base) { |f| seen << f }
        \\[Dir["*.h", "sub/*.h", base: base], Dir.glob(["*.h", "sub/*.h"], base: base), r, seen, Dir.glob("{a", base: base),
        \\ (begin; Dir.glob("a\0b"); rescue ArgumentError => e; e.message; end)].inspect
    );
}

test "Dir.mkdir creates a directory and raises for one that exists" {
    const mem = testing.allocator;
    var scratch = try Scratch.init(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    const src = try std.fmt.allocPrint(mem,
        \\base = "{s}"
        \\made = Dir.mkdir(File.join(base, "fresh"))
        \\again = begin; Dir.mkdir(File.join(base, "fresh")); rescue SystemCallError => e; e.class; end
        \\[made, Dir.exist?(File.join(base, "fresh")), again].inspect
    , .{scratch.root});
    defer mem.free(src);
    const out = try vm.evalString(mem, src);
    try testing.expectEqualStrings("[0, true, Errno::EEXIST]", out.cast(RString).slice());
}

test "Dir.entries and Dir.children read a directory, raising for one that isn't there" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[[".", "..", ".hdir", "d.c", "deep", "e.h"], [".hdir", "d.c", "deep", "e.h"], Errno::ENOENT, true, false]
    ,
        \\sub = File.join(base, "sub")
        \\missing = begin; Dir.entries(File.join(base, "nope")); rescue SystemCallError => e; e.class; end
        \\[Dir.entries(sub), Dir.children(sub), missing, Dir.exist?(sub), Dir.exist?(File.join(base, "a.c"))].inspect
    );
}

test "Dir entry methods return names in the requested encoding" {
    const mem = testing.allocator;
    var scratch = try globTree(mem);
    defer scratch.deinit();
    const vm = try Process.init(mem);
    defer vm.deinit(mem);

    try expectGlob(vm, mem, scratch,
        \\[[#<Encoding:BINARY (ASCII-8BIT)>], [#<Encoding:BINARY (ASCII-8BIT)>], [#<Encoding:BINARY (ASCII-8BIT)>], [#<Encoding:UTF-8>], TypeError]
    ,
        \\sub = File.join(base, "sub")
        \\bad = begin; Dir.children(sub, encoding: 1); rescue TypeError => e; e.class; end
        \\[Dir.children(sub, encoding: "binary"), Dir.each_child(sub, encoding: Encoding::BINARY).to_a,
        \\ Dir.new(sub, encoding: Encoding::BINARY).children, Dir.entries(sub, encoding: "utf-8")].map { |a| a.map(&:encoding).uniq }.push(bad).inspect
    );
}
