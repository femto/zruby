//! Zig's own test runner, over every nth test when `ZRUBY_TEST_SHARD` is "index/count".
//! `zig build test` runs one process per shard, since a process runs its tests serially.
const std = @import("std");
const builtin = @import("builtin");
// Copied beside this file by build.zig.
const runner = @import("std_test_runner.zig");

pub const std_options = runner.std_options;
pub const fuzz = runner.fuzz;

pub fn main(init: std.process.Init.Minimal) void {
    if (init.environ.getPosix("ZRUBY_TEST_SHARD")) |spec| {
        builtin.test_functions = shard(builtin.test_functions, spec) catch |err|
            std.debug.panic("ZRUBY_TEST_SHARD={s}: {t}", .{ spec, err });
    }
    runner.main(init);
}

fn shard(tests: []const std.lang.TestFn, spec: []const u8) ![]const std.lang.TestFn {
    const slash = std.mem.indexOfScalar(u8, spec, '/') orelse return error.MissingCount;
    const index = try std.fmt.parseUnsigned(usize, spec[0..slash], 10);
    const count = try std.fmt.parseUnsigned(usize, spec[slash + 1 ..], 10);
    if (index >= count) return error.IndexOutOfRange;

    var mine: std.ArrayList(std.lang.TestFn) = .empty;
    var i = index;
    while (i < tests.len) : (i += count) try mine.append(std.heap.page_allocator, tests[i]);
    return mine.items;
}
