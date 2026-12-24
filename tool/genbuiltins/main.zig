const std = @import("std");
const builtins = @import("builtins");
const iseq_binary = builtins.iseq_binary;
const lz4 = builtins.lz4;
const primitive = builtins.primitive;

const EmbeddedRecord = struct {
    path: []const u8,
    offset: usize,
    len: usize,
    raw_len: usize,
};

const PackedArchive = struct {
    blob: []const u8,
    entries: []const EmbeddedRecord,
};

const ArchiveBuilder = struct {
    blob: std.ArrayList(u8) = .empty,
    records: std.ArrayList(EmbeddedRecord) = .empty,
    target_hash: u64,
    compressor: *lz4.Compressor,

    fn append(self: *ArchiveBuilder, alloc: std.mem.Allocator, path: []const u8, enc: builtins.EncodedISeq) !void {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const raw = try iseq_binary.dumpWithTargetHash(scratch.allocator(), &.{enc}, self.target_hash);
        const compressed = try self.compressor.compress(scratch.allocator(), raw);
        const offset = self.blob.items.len;
        try self.blob.appendSlice(alloc, compressed);
        try self.records.append(alloc, .{
            .path = path,
            .offset = offset,
            .len = compressed.len,
            .raw_len = raw.len,
        });
    }

    fn finish(self: *ArchiveBuilder, alloc: std.mem.Allocator) !PackedArchive {
        std.mem.sort(EmbeddedRecord, self.records.items, {}, struct {
            fn lessThan(_: void, a: EmbeddedRecord, b: EmbeddedRecord) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);

        for (self.records.items[0..self.records.items.len -| 1], self.records.items[1..]) |a, b| {
            if (std.mem.eql(u8, a.path, b.path)) {
                std.debug.panic("duplicate embedded path: {s}", .{a.path});
            }
        }

        return .{
            .blob = try self.blob.toOwnedSlice(alloc),
            .entries = try self.records.toOwnedSlice(alloc),
        };
    }
};

fn packArchive(
    alloc: std.mem.Allocator,
    compressor: *lz4.Compressor,
    paths: []const []const u8,
    encoded: []const builtins.EncodedISeq,
    target_hash: u64,
) !PackedArchive {
    std.debug.assert(paths.len == encoded.len);
    var builder = ArchiveBuilder{ .target_hash = target_hash, .compressor = compressor };
    for (paths, encoded) |path, enc| {
        try builder.append(alloc, path, enc);
    }
    return try builder.finish(alloc);
}

fn compileAndAppend(
    alloc: std.mem.Allocator,
    release_builder: *ArchiveBuilder,
    test_builder: *ArchiveBuilder,
    logical_path: []const u8,
    src: []const u8,
) !void {
    var file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer file_arena.deinit();
    const enc = builtins.compileUserFile(file_arena.allocator(), logical_path, src, null) catch |err| {
        std.debug.print("genbuiltins: failed to compile {s}: {t}\n", .{ logical_path, err });
        return err;
    };
    try release_builder.append(alloc, logical_path, enc);
    try test_builder.append(alloc, logical_path, enc);
}

fn writeEntries(w: *std.Io.Writer, name: []const u8, entries: []const EmbeddedRecord) !void {
    try w.print("pub const {s} = [_]EmbeddedEntry{{\n", .{name});
    for (entries) |e| {
        try w.print("    .{{ .path = \"{f}\", .offset = {d}, .len = {d}, .raw_len = {d} }},\n", .{
            std.zig.fmtString(e.path),
            e.offset,
            e.len,
            e.raw_len,
        });
    }
    try w.writeAll("};\n");
}

const GemMeta = struct {
    name: []const u8,
    version: []const u8,
    deps: []const []const u8,
    files: []const []const u8,
    executables: []const []const u8 = &.{},
};

const FilePatch = struct {
    logical_path: []const u8,
    needle: []const u8,
    replacement: []const u8,
    applied: bool = false,
};

fn applyPatches(alloc: std.mem.Allocator, patches: []FilePatch, logical_path: []const u8, raw: []const u8) ![]const u8 {
    var src = raw;
    for (patches) |*p| {
        if (!std.mem.eql(u8, p.logical_path, logical_path)) continue;
        const pos = std.mem.indexOf(u8, src, p.needle) orelse
            std.debug.panic("patch target not found in {s}: {s}", .{ logical_path, p.needle });
        src = try std.mem.concat(alloc, u8, &.{
            src[0..pos],
            p.replacement,
            src[pos + p.needle.len ..],
        });
        p.applied = true;
    }
    return src;
}

fn splitCsv(alloc: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    if (raw.len == 0) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |item| {
        if (item.len > 0) try out.append(alloc, item);
    }
    return try out.toOwnedSlice(alloc);
}

fn writeRubyString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    for (s) |b| switch (b) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        '#' => try w.writeAll("\\#"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => if (b >= 0x20 and b < 0x7f)
            try w.writeByte(b)
        else
            try w.print("\\x{x:0>2}", .{b}),
    };
    try w.writeByte('"');
}

const DataFile = struct {
    rel: []const u8,
    content: []const u8,
};

const FileSet = struct {
    name: []const u8,
    files: []const DataFile,
};

/// The Ruby that registers one set of files with `ZRuby::EmbeddedFiles`.
fn generateEmbeddedFilesRuby(alloc: std.mem.Allocator, set: FileSet) ![]const u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    for (set.files) |f| {
        hasher.update(f.rel);
        hasher.update("\x00");
        hasher.update(f.content);
        hasher.update("\x00");
    }
    var digest_bytes: [32]u8 = undefined;
    hasher.final(&digest_bytes);
    const digest_hex = std.fmt.bytesToHex(digest_bytes[0..8], .lower);

    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.writeAll("# frozen_string_literal: true\nZRuby::EmbeddedFiles::SETS[");
    try writeRubyString(&out.writer, set.name);
    try out.writer.print("] = [\"{s}\", {{\n", .{digest_hex});
    for (set.files) |f| {
        try out.writer.writeAll("  ");
        try writeRubyString(&out.writer, f.rel);
        try out.writer.writeAll(" => ");
        try writeRubyString(&out.writer, f.content);
        try out.writer.writeAll(",\n");
    }
    try out.writer.writeAll("}.freeze].freeze\n");
    return out.written();
}

/// `VERSION = "1.2.3"` from a gem's version.rb.
fn parseGemVersion(src: []const u8) ?[]const u8 {
    const needle = "VERSION = \"";
    const start = (std.mem.indexOf(u8, src, needle) orelse return null) + needle.len;
    const end = std.mem.indexOfScalarPos(u8, src, start, '"') orelse return null;
    return src[start..end];
}

fn writeGemList(w: *std.Io.Writer, const_name: []const u8, gems: []const GemMeta) !void {
    try w.print("    {s} = [\n", .{const_name});
    for (gems) |g| {
        try w.writeAll("      [");
        try writeRubyString(w, g.name);
        try w.writeAll(", ");
        try writeRubyString(w, g.version);
        try w.writeAll(", [\"lib\"].freeze, [");
        for (g.deps, 0..) |d, i| {
            if (i > 0) try w.writeAll(", ");
            try writeRubyString(w, d);
        }
        try w.writeAll("].freeze, {");
        for (g.files, 0..) |f, i| {
            if (i > 0) try w.writeAll(", ");
            try writeRubyString(w, f);
            try w.writeAll(" => true");
        }
        try w.writeAll("}.freeze, [");
        for (g.executables, 0..) |e, i| {
            if (i > 0) try w.writeAll(", ");
            try writeRubyString(w, e);
        }
        try w.writeAll("].freeze].freeze,\n");
    }
    try w.writeAll("    ].freeze\n");
}

fn generateEmbeddedGemsRuby(
    alloc: std.mem.Allocator,
    bundled: []const GemMeta,
    defaults: []const GemMeta,
) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    try out.writer.writeAll(
        \\# frozen_string_literal: true
        \\module Gem
        \\  module ZRubyEmbedded
        \\
    );
    try writeGemList(&out.writer, "BUNDLED_GEMS", bundled);
    try writeGemList(&out.writer, "DEFAULT_GEMS", defaults);
    try out.writer.writeAll(
        \\  end
        \\end
        \\
    );
    return out.written();
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const io = init.io;

    var args = try init.minimal.args.iterateAllocator(scratch);
    defer args.deinit();

    _ = args.next(); // exe
    const out_dir_path = args.next() orelse {
        std.debug.print("Usage: genbuiltins <output_dir> [--ruby-version <v>] [--embed <logical> <file>]... [--embed-gem <name> <ver> <deps> <lib_dir>]... [--default-gem <name> <ver> <files>]... [dep_files...]\n", .{});
        return error.InvalidArgs;
    };

    var ruby_version: []const u8 = "4.1.0";
    var patches: std.ArrayList(FilePatch) = .empty;
    var exclude_prefixes: std.ArrayList([]const u8) = .empty;
    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    const compressor = try scratch.create(lz4.Compressor);
    const release_hash = iseq_binary.computeTargetHashForTable(&primitive.base_table);
    const test_hash = iseq_binary.computeTargetHashForTable(&primitive.all_table);
    var release_embed = ArchiveBuilder{ .target_hash = release_hash, .compressor = compressor };
    var test_embed = ArchiveBuilder{ .target_hash = test_hash, .compressor = compressor };
    var bundled_gems: std.ArrayList(GemMeta) = .empty;
    var default_gems: std.ArrayList(GemMeta) = .empty;
    var file_sets: std.ArrayList(FileSet) = .empty;

    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--ruby-version")) {
            ruby_version = args.next() orelse return error.InvalidArgs;
        } else if (std.mem.eql(u8, arg, "--exclude")) {
            const logical_path = args.next() orelse return error.InvalidArgs;
            try seen_paths.put(scratch, logical_path, {});
        } else if (std.mem.eql(u8, arg, "--exclude-prefix")) {
            const pfx = args.next() orelse return error.InvalidArgs;
            try exclude_prefixes.append(scratch, pfx);
        } else if (std.mem.eql(u8, arg, "--patch")) {
            const logical_path = args.next() orelse return error.InvalidArgs;
            const needle = args.next() orelse return error.InvalidArgs;
            const replacement = args.next() orelse return error.InvalidArgs;
            try patches.append(scratch, .{
                .logical_path = logical_path,
                .needle = needle,
                .replacement = replacement,
            });
        } else if (std.mem.eql(u8, arg, "--embed")) {
            const logical_path = args.next() orelse return error.InvalidArgs;
            const file_path = args.next() orelse return error.InvalidArgs;
            const raw = try std.Io.Dir.cwd().readFileAlloc(io, file_path, scratch, .unlimited);
            const src = try applyPatches(scratch, patches.items, logical_path, raw);
            const gop = try seen_paths.getOrPut(scratch, logical_path);
            if (gop.found_existing) std.debug.panic("duplicate embedded path: {s}", .{logical_path});
            try compileAndAppend(scratch, &release_embed, &test_embed, logical_path, src);
        } else if (std.mem.eql(u8, arg, "--embed-prim")) {
            const logical_path = args.next() orelse return error.InvalidArgs;
            const file_path = args.next() orelse return error.InvalidArgs;
            const needle = args.next() orelse return error.InvalidArgs;
            const replacement = args.next() orelse return error.InvalidArgs;
            const raw = try std.Io.Dir.cwd().readFileAlloc(io, file_path, scratch, .unlimited);
            const pos = std.mem.indexOf(u8, raw, needle) orelse
                std.debug.panic("patch target not found in {s}: {s}", .{ file_path, needle });
            const src = try std.mem.concat(scratch, u8, &.{
                raw[0..pos],
                replacement,
                raw[pos + needle.len ..],
            });
            const gop = try seen_paths.getOrPut(scratch, logical_path);
            if (gop.found_existing) std.debug.panic("duplicate embedded path: {s}", .{logical_path});
            var file_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer file_arena.deinit();
            const rel_enc = try builtins.compileUserFile(file_arena.allocator(), logical_path, src, &primitive.base_table);
            const tst_enc = try builtins.compileUserFile(file_arena.allocator(), logical_path, src, &primitive.all_table);
            try release_embed.append(scratch, logical_path, rel_enc);
            try test_embed.append(scratch, logical_path, tst_enc);
        } else if (std.mem.eql(u8, arg, "--embed-dir")) {
            const prefix = args.next() orelse return error.InvalidArgs;
            const dir_path = args.next() orelse return error.InvalidArgs;

            var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
            defer dir.close(io);

            var rel_files: std.ArrayList([]const u8) = .empty;
            var walker = try dir.walk(scratch);
            defer walker.deinit(io);
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.basename, ".rb")) continue;
                try rel_files.append(scratch, try scratch.dupe(u8, entry.path));
            }
            std.mem.sort([]const u8, rel_files.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lessThan);

            for (rel_files.items) |rel| {
                const logical_path = try std.fmt.allocPrint(scratch, "{s}/{s}", .{ prefix, rel });
                var excluded = false;
                for (exclude_prefixes.items) |pfx| {
                    if (std.mem.startsWith(u8, logical_path, pfx)) {
                        excluded = true;
                        break;
                    }
                }
                if (excluded) continue;
                const gop = try seen_paths.getOrPut(scratch, logical_path);
                if (gop.found_existing) continue;
                const raw = try dir.readFileAlloc(io, rel, scratch, .unlimited);
                const src = try applyPatches(scratch, patches.items, logical_path, raw);
                try compileAndAppend(scratch, &release_embed, &test_embed, logical_path, src);
            }
        } else if (std.mem.eql(u8, arg, "--embed-gem")) {
            const name = args.next() orelse return error.InvalidArgs;
            const version = args.next() orelse return error.InvalidArgs;
            const deps_csv = args.next() orelse return error.InvalidArgs;
            const lib_dir_path = args.next() orelse return error.InvalidArgs;

            var dir = try std.Io.Dir.cwd().openDir(io, lib_dir_path, .{ .iterate = true });
            defer dir.close(io);

            var rel_files: std.ArrayList([]const u8) = .empty;
            var walker = try dir.walk(scratch);
            defer walker.deinit(io);
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                if (!std.mem.endsWith(u8, entry.basename, ".rb")) continue;
                try rel_files.append(scratch, try scratch.dupe(u8, entry.path));
            }
            std.mem.sort([]const u8, rel_files.items, {}, struct {
                fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lessThan);

            for (rel_files.items) |rel| {
                const raw = try dir.readFileAlloc(io, rel, scratch, .unlimited);
                const logical_path = try std.fmt.allocPrint(
                    scratch,
                    "gems/{s}/gems/{s}-{s}/lib/{s}",
                    .{ ruby_version, name, version, rel },
                );
                const gop = try seen_paths.getOrPut(scratch, logical_path);
                if (gop.found_existing) std.debug.panic("duplicate embedded path: {s}", .{logical_path});
                const src = try applyPatches(scratch, patches.items, logical_path, raw);
                try compileAndAppend(scratch, &release_embed, &test_embed, logical_path, src);
            }

            try bundled_gems.append(scratch, .{
                .name = name,
                .version = version,
                .deps = try splitCsv(scratch, deps_csv),
                .files = try rel_files.toOwnedSlice(scratch),
            });
        } else if (std.mem.eql(u8, arg, "--embed-files")) {
            // --embed-files <set> <suffixes> <dir>: non-Ruby files, for
            // `ZRuby::EmbeddedFiles`. No suffixes takes every file.
            const name = args.next() orelse return error.InvalidArgs;
            const suffixes = try splitCsv(scratch, args.next() orelse return error.InvalidArgs);
            const dir_path = args.next() orelse return error.InvalidArgs;
            var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
            defer dir.close(io);

            var files: std.ArrayList(DataFile) = .empty;
            var walker = try dir.walk(scratch);
            defer walker.deinit(io);
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                const wanted = suffixes.len == 0 or for (suffixes) |suffix| {
                    if (std.mem.endsWith(u8, entry.basename, suffix)) break true;
                } else false;
                if (!wanted) continue;
                const rel = try scratch.dupe(u8, entry.path);
                try files.append(scratch, .{ .rel = rel, .content = try dir.readFileAlloc(io, rel, scratch, .unlimited) });
            }
            if (files.items.len == 0) std.debug.panic("no files to embed in {s}", .{dir_path});
            std.mem.sort(DataFile, files.items, {}, struct {
                fn lessThan(_: void, a: DataFile, b: DataFile) bool {
                    return std.mem.lessThan(u8, a.rel, b.rel);
                }
            }.lessThan);
            try file_sets.append(scratch, .{ .name = name, .files = try files.toOwnedSlice(scratch) });
        } else if (std.mem.eql(u8, arg, "--default-gem")) {
            const name = args.next() orelse return error.InvalidArgs;
            const version = args.next() orelse return error.InvalidArgs;
            const files_csv = args.next() orelse return error.InvalidArgs;
            try default_gems.append(scratch, .{
                .name = name,
                .version = version,
                .deps = &.{},
                .files = try splitCsv(scratch, files_csv),
            });
        } else if (std.mem.eql(u8, arg, "--default-gem-exe")) {
            // --default-gem-exe <name> <version.rb> <executables> <exe_dir>: a default gem
            // whose library is `<name>.rb` and `<name>/`, already embedded.
            const name = args.next() orelse return error.InvalidArgs;
            const version_path = args.next() orelse return error.InvalidArgs;
            const executables = try splitCsv(scratch, args.next() orelse return error.InvalidArgs);
            const exe_dir_path = args.next() orelse return error.InvalidArgs;

            const version_src = try std.Io.Dir.cwd().readFileAlloc(io, version_path, scratch, .unlimited);
            const version = parseGemVersion(version_src) orelse
                std.debug.panic("no VERSION in {s}", .{version_path});

            const main_file = try std.fmt.allocPrint(scratch, "{s}.rb", .{name});
            const lib_prefix = try std.fmt.allocPrint(scratch, "{s}/", .{name});
            var files: std.ArrayList([]const u8) = .empty;
            for (release_embed.records.items) |record| {
                if (!std.mem.startsWith(u8, record.path, ruby_version)) continue;
                const rel = record.path[ruby_version.len + 1 ..];
                if (std.mem.eql(u8, rel, main_file) or std.mem.startsWith(u8, rel, lib_prefix))
                    try files.append(scratch, rel);
            }
            if (files.items.len == 0) std.debug.panic("default gem {s} has no embedded files", .{name});

            var exe_dir = try std.Io.Dir.cwd().openDir(io, exe_dir_path, .{});
            defer exe_dir.close(io);
            for (executables) |exe| {
                const logical_path = try std.fmt.allocPrint(
                    scratch,
                    "gems/{s}/gems/{s}-{s}/exe/{s}",
                    .{ ruby_version, name, version, exe },
                );
                const raw = try exe_dir.readFileAlloc(io, exe, scratch, .unlimited);
                try compileAndAppend(scratch, &release_embed, &test_embed, logical_path, raw);
            }

            try default_gems.append(scratch, .{
                .name = name,
                .version = version,
                .deps = &.{},
                .files = try files.toOwnedSlice(scratch),
                .executables = executables,
            });
        }
    }

    for (patches.items) |p| {
        if (!p.applied) std.debug.panic("unused --patch for {s}", .{p.logical_path});
    }

    if (bundled_gems.items.len > 0 or default_gems.items.len > 0) {
        const gems_logical_path = try std.fmt.allocPrint(
            scratch,
            "{s}/rubygems/defaults/zruby_gems.rb",
            .{ruby_version},
        );
        const gems_src = try generateEmbeddedGemsRuby(scratch, bundled_gems.items, default_gems.items);
        try compileAndAppend(scratch, &release_embed, &test_embed, gems_logical_path, gems_src);
    }

    for (file_sets.items) |set| {
        const logical_path = try std.fmt.allocPrint(
            scratch,
            "{s}/zruby/embedded_files/{s}.rb",
            .{ ruby_version, set.name },
        );
        try compileAndAppend(scratch, &release_embed, &test_embed, logical_path, try generateEmbeddedFilesRuby(scratch, set));
    }

    var lazy_names: [builtins.lazy_features.len][]const u8 = undefined;
    for (builtins.lazy_features, 0..) |f, i| lazy_names[i] = f.name;

    // 1. Release bundle: eager core + lazy builtins + embedded stdlib, base primitives only
    const release_split = try builtins.compileSplitFeatures(scratch, &builtins.eager_features, &builtins.lazy_features, &primitive.base_table);
    const release_bytes = try iseq_binary.dumpWithTargetHash(scratch, release_split.eager, release_hash);
    const release_lazy = try packArchive(scratch, compressor, &lazy_names, release_split.lazy, release_hash);
    const release_embedded = try release_embed.finish(scratch);

    // 2. Test/Debug bundle: eager core + test builtins + lazy builtins + embedded stdlib, all primitives
    const test_split = try builtins.compileSplitFeatures(scratch, &builtins.all_eager_features, &builtins.lazy_features, &primitive.all_table);
    const test_bytes = try iseq_binary.dumpWithTargetHash(scratch, test_split.eager, test_hash);
    const test_lazy = try packArchive(scratch, compressor, &lazy_names, test_split.lazy, test_hash);
    const test_embedded = try test_embed.finish(scratch);

    var out_dir = try std.Io.Dir.cwd().createDirPathOpen(io, out_dir_path, .{});
    defer out_dir.close(io);

    try out_dir.writeFile(io, .{ .sub_path = "builtins.bin", .data = release_bytes });
    try out_dir.writeFile(io, .{ .sub_path = "builtins_test.bin", .data = test_bytes });
    try out_dir.writeFile(io, .{ .sub_path = "lazy_builtins.bin", .data = release_lazy.blob });
    try out_dir.writeFile(io, .{ .sub_path = "lazy_builtins_test.bin", .data = test_lazy.blob });
    try out_dir.writeFile(io, .{ .sub_path = "embedded.bin", .data = release_embedded.blob });
    try out_dir.writeFile(io, .{ .sub_path = "embedded_test.bin", .data = test_embedded.blob });

    var zig_src: std.Io.Writer.Allocating = .init(scratch);
    try zig_src.writer.writeAll(
        \\pub const EmbeddedEntry = struct {
        \\    path: []const u8,
        \\    offset: usize,
        \\    len: usize,
        \\    raw_len: usize,
        \\};
        \\pub const release_data: []align(8) const u8 = @alignCast(@embedFile("builtins.bin"));
        \\pub const test_data: []align(8) const u8 = @alignCast(@embedFile("builtins_test.bin"));
        \\pub const release_lazy_builtins_blob: []const u8 = @embedFile("lazy_builtins.bin");
        \\pub const test_lazy_builtins_blob: []const u8 = @embedFile("lazy_builtins_test.bin");
        \\pub const release_embedded_blob: []const u8 = @embedFile("embedded.bin");
        \\pub const test_embedded_blob: []const u8 = @embedFile("embedded_test.bin");
        \\
    );
    try writeEntries(&zig_src.writer, "release_lazy_builtins_entries", release_lazy.entries);
    try writeEntries(&zig_src.writer, "test_lazy_builtins_entries", test_lazy.entries);
    try writeEntries(&zig_src.writer, "release_embedded_entries", release_embedded.entries);
    try writeEntries(&zig_src.writer, "test_embedded_entries", test_embedded.entries);

    try out_dir.writeFile(io, .{ .sub_path = "builtins_data.zig", .data = zig_src.written() });
}
