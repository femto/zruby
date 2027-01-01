const std = @import("std");
const Enc = @import("enc.zig").Enc;
const onig = @import("onig.zig");
const coderange = @import("coderange.zig");
const CodeRange = coderange.CodeRange;

pub const Walker = struct {
    enc: *const onig.c.OnigEncodingType,
    single: bool,
    /// Every byte that isn't a continuation byte starts a character.
    valid_utf8: bool,

    pub fn init(enc: Enc, cr: CodeRange) Walker {
        return .{
            .enc = onig.encodingFor(enc),
            .single = cr == .seven_bit or enc == .ascii_8bit,
            .valid_utf8 = cr == .valid and enc == .utf_8,
        };
    }

    /// Bytes in the character at the head of `bytes`, which must be non-empty.
    /// Never zero, and an invalid byte counts as one character, so a walk over
    /// a broken string still terminates and still has a length.
    pub fn charLen(self: Walker, bytes: []const u8) usize {
        if (self.single) return 1;
        return switch (onig.preciseLen(self.enc, bytes)) {
            .char => |n| n,
            else => 1,
        };
    }

    /// How many characters `bytes` holds.
    pub fn count(self: Walker, bytes: []const u8) usize {
        if (self.single) return bytes.len;
        if (self.valid_utf8) return utf8.count(bytes);

        var i: usize = 0;
        var n: usize = 0;
        while (i < bytes.len) {
            if (bytes[i] < 0x80) {
                const j = coderange.searchNonAscii(bytes[i..]) orelse return n + (bytes.len - i);
                i += j;
                n += j;
            }
            i += self.charLen(bytes[i..]);
            n += 1;
        }
        return n;
    }

    /// Byte offset where character `n` starts, or `bytes.len` when there are
    /// fewer than `n` characters.
    pub fn offsetOf(self: Walker, bytes: []const u8, n: usize) usize {
        if (self.single) return @min(n, bytes.len);
        if (self.valid_utf8) return utf8.offsetOf(bytes, n);

        var i: usize = 0;
        var left = n;
        while (left > 0 and i < bytes.len) {
            if (bytes[i] < 0x80) {
                // At most `left` characters are still wanted, so the search can
                // stop there rather than at the end of the string.
                const limit = @min(bytes.len, i + left);
                const j = coderange.searchNonAscii(bytes[i..limit]) orelse return limit;
                i += j;
                left -= j;
                if (left == 0) return i;
            }
            i += self.charLen(bytes[i..]);
            left -= 1;
        }
        return i;
    }
};

/// `Walker`'s functions for valid UTF-8, which don't need to look at a character as a whole.
const utf8 = struct {
    const width = 32;
    const Block = @Vector(width, u8);

    /// Whether each byte starts a character. As signed bytes, the continuation bytes 0x80 to
    /// 0xbf are the lowest there are.
    fn starts(block: Block) @Vector(width, bool) {
        return @as(@Vector(width, i8), @bitCast(block)) > @as(@Vector(width, i8), @splat(-65));
    }

    fn isStart(byte: u8) bool {
        return byte & 0xc0 != 0x80;
    }

    fn ones(mask: @Vector(width, bool)) Block {
        return @select(u8, mask, @as(Block, @splat(1)), @as(Block, @splat(0)));
    }

    fn count(bytes: []const u8) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (bytes.len - i >= width) {
            // As many blocks as a byte can count.
            const blocks = @min((bytes.len - i) / width, 255);
            var sums: Block = @splat(0);
            for (0..blocks) |_| {
                sums += ones(starts(bytes[i..][0..width].*));
                i += width;
            }
            n += @reduce(.Add, @as(@Vector(width, u16), sums));
        }
        for (bytes[i..]) |byte| n += @intFromBool(isStart(byte));
        return n;
    }

    fn offsetOf(bytes: []const u8, n: usize) usize {
        var left = n;
        var i: usize = 0;
        while (bytes.len - i >= width) : (i += width) {
            const found = @reduce(.Add, ones(starts(bytes[i..][0..width].*)));
            if (found > left) break;
            left -= found;
        }
        while (i < bytes.len) : (i += 1) {
            if (!isStart(bytes[i])) continue;
            if (left == 0) return i;
            left -= 1;
        }
        return bytes.len;
    }
};

const testing = std.testing;

fn walk(enc: Enc, cr: CodeRange) Walker {
    return Walker.init(enc, cr);
}

test "a 7-bit string is one byte per character" {
    const w = walk(.utf_8, .seven_bit);
    try testing.expectEqual(5, w.count("hello"));
    try testing.expectEqual(3, w.offsetOf("hello", 3));
    try testing.expectEqual(5, w.offsetOf("hello", 99));
}

test "a multi-byte string counts characters, not bytes" {
    const w = walk(.utf_8, .valid);
    // "aé漢" — one, two and three bytes.
    const s = "a\xc3\xa9\xe6\xbc\xa2";
    try testing.expectEqual(6, s.len);
    try testing.expectEqual(3, w.count(s));
    try testing.expectEqual(0, w.offsetOf(s, 0));
    try testing.expectEqual(1, w.offsetOf(s, 1));
    try testing.expectEqual(3, w.offsetOf(s, 2));
    try testing.expectEqual(6, w.offsetOf(s, 3));
    try testing.expectEqual(6, w.offsetOf(s, 4));
}

test "the ASCII shortcut lands on the same offsets as a character walk" {
    const w = walk(.utf_8, .valid);
    // Long enough that the word-at-a-time search runs, with a multi-byte
    // character on either side of it.
    const s = "\xc3\xa9" ++ "abcdefghijklmnopqrstuvwxyz" ++ "\xc3\xa9" ++ "tail";
    try testing.expectEqual(32, w.count(s));
    var off: usize = 0;
    for (0..w.count(s)) |i| {
        try testing.expectEqual(off, w.offsetOf(s, i));
        off += w.charLen(s[off..]);
    }
    try testing.expectEqual(s.len, off);
}

test "valid UTF-8 lands on the same offsets as a character walk" {
    const pieces = [_][]const u8{ "a", "bcdefgh", "\u{7f}", "\u{80}", "\u{7ff}", "\u{800}", "\u{ffff}", "\u{10000}", "\u{10ffff}" };
    var prng: std.Random.DefaultPrng = .init(testing.random_seed);
    const random = prng.random();
    const fast = walk(.utf_8, .valid);
    // The same bytes, a character at a time.
    const slow = walk(.utf_8, .unknown);

    var buf: [20_000]u8 = undefined;
    for (0..200) |round| {
        // Mostly around the width of a block, and some past what one byte can count.
        const max = if (round % 20 == 0) buf.len else 100;
        var len: usize = 0;
        const target = random.uintLessThan(usize, max);
        while (len < target) {
            const piece = pieces[random.uintLessThan(usize, pieces.len)];
            if (len + piece.len > buf.len) break;
            @memcpy(buf[len..][0..piece.len], piece);
            len += piece.len;
        }
        const s = buf[0..len];
        const total = slow.count(s);
        try testing.expectEqual(total, fast.count(s));
        const step = @max(1, total / 100);
        var n: usize = 0;
        while (n <= total + 1) : (n += step) try testing.expectEqual(slow.offsetOf(s, n), fast.offsetOf(s, n));
    }

    const ascii: [10_000]u8 = @splat('a');
    try testing.expectEqual(ascii.len, fast.count(&ascii));
    try testing.expectEqual(ascii.len, fast.offsetOf(&ascii, ascii.len + 1));
}

test "a broken string counts each bad byte as a character" {
    const w = walk(.utf_8, .broken);
    // A stray continuation byte, then a truncated two-byte character.
    try testing.expectEqual(3, w.count("a\x80\xc3"));
    try testing.expectEqual(1, w.offsetOf("a\x80\xc3", 1));
    try testing.expectEqual(2, w.offsetOf("a\x80\xc3", 2));
}

test "binary is one byte per character whatever the bytes" {
    const w = walk(.ascii_8bit, .valid);
    try testing.expectEqual(3, w.count("\xe6\xbc\xa2"));
    try testing.expectEqual(2, w.offsetOf("\xe6\xbc\xa2", 2));
}
