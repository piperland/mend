const std = @import("std");

pub const Decoded = struct {
    cp: u21,
    len: u3,
};

pub const TypographicQuote = enum {
    double,
    single,
};

/// Returns true if `input` starts with the 3-byte UTF-8 BOM (EF BB BF).
pub inline fn hasBom(input: []const u8) bool {
    return input.len >= 3 and input[0] == 0xEF and input[1] == 0xBB and input[2] == 0xBF;
}

/// Returns true for RFC 8259 JSON whitespace (space, tab, LF, CR).
pub inline fn isJsonWhitespace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

/// Decodes a single UTF-8 codepoint strictly (rejects overlong, surrogates, > U+10FFFF).
pub fn decode(bytes: []const u8) error{InvalidUtf8}!Decoded {
    if (bytes.len == 0) return error.InvalidUtf8;
    const b0 = bytes[0];
    if (b0 < 0x80) {
        return .{ .cp = b0, .len = 1 };
    } else if (b0 >= 0xC2 and b0 <= 0xDF) {
        if (bytes.len < 2) return error.InvalidUtf8;
        const b1 = bytes[1];
        if ((b1 & 0xC0) != 0x80) return error.InvalidUtf8;
        const cp: u21 = (@as(u21, b0 & 0x1F) << 6) | @as(u21, b1 & 0x3F);
        return .{ .cp = cp, .len = 2 };
    } else if (b0 >= 0xE0 and b0 <= 0xEF) {
        if (bytes.len < 3) return error.InvalidUtf8;
        const b1 = bytes[1];
        const b2 = bytes[2];
        if ((b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80) return error.InvalidUtf8;
        // Overlong check for E0 and surrogate check for ED.
        if (b0 == 0xE0 and b1 < 0xA0) return error.InvalidUtf8;
        if (b0 == 0xED and b1 >= 0xA0) return error.InvalidUtf8;
        const cp: u21 = (@as(u21, b0 & 0x0F) << 12) |
            (@as(u21, b1 & 0x3F) << 6) |
            @as(u21, b2 & 0x3F);
        return .{ .cp = cp, .len = 3 };
    } else if (b0 >= 0xF0 and b0 <= 0xF4) {
        if (bytes.len < 4) return error.InvalidUtf8;
        const b1 = bytes[1];
        const b2 = bytes[2];
        const b3 = bytes[3];
        if ((b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80 or (b3 & 0xC0) != 0x80) {
            return error.InvalidUtf8;
        }
        if (b0 == 0xF0 and b1 < 0x90) return error.InvalidUtf8;
        if (b0 == 0xF4 and b1 > 0x8F) return error.InvalidUtf8;
        const cp: u21 = (@as(u21, b0 & 0x07) << 18) |
            (@as(u21, b1 & 0x3F) << 12) |
            (@as(u21, b2 & 0x3F) << 6) |
            @as(u21, b3 & 0x3F);
        return .{ .cp = cp, .len = 4 };
    }
    return error.InvalidUtf8;
}

/// Returns expected UTF-8 byte length for lead byte, or null if invalid lead byte.
pub inline fn sequenceLen(lead: u8) ?u3 {
    if (lead < 0x80) return 1;
    if (lead >= 0xC2 and lead <= 0xDF) return 2;
    if (lead >= 0xE0 and lead <= 0xEF) return 3;
    if (lead >= 0xF0 and lead <= 0xF4) return 4;
    return null;
}

/// Validates that `bytes` is well-formed UTF-8.
pub fn isValidUtf8(bytes: []const u8) bool {
    var i: usize = 0;
    while (i < bytes.len) {
        if (bytes[i] < 0x80) {
            i += 1;
            continue;
        }
        const dec = decode(bytes[i..]) catch return false;
        i += dec.len;
    }
    return true;
}

/// Returns true for recognized nonstandard Unicode whitespace characters.
pub fn isNonstandardWhitespace(cp: u21) bool {
    return switch (cp) {
        0x00A0, // NO-BREAK SPACE
        0x1680, // OGHAM SPACE MARK
        0x2000...0x200A, // EN QUAD .. HAIR SPACE
        0x2028, // LINE SEPARATOR
        0x2029, // PARAGRAPH SEPARATOR
        0x202F, // NARROW NO-BREAK SPACE
        0x205F, // MEDIUM MATHEMATICAL SPACE
        0x3000, // IDEOGRAPHIC SPACE
        0xFEFF, // ZERO WIDTH NO-BREAK SPACE
        => true,
        else => false,
    };
}

/// Classifies recognized typographic / smart quotation marks.
pub fn classifyTypographicQuote(cp: u21) ?TypographicQuote {
    return switch (cp) {
        0x201C, // LEFT DOUBLE QUOTATION MARK “
        0x201D, // RIGHT DOUBLE QUOTATION MARK ”
        0x201E, // DOUBLE LOW-9 QUOTATION MARK „
        0x201F, // DOUBLE HIGH-REVERSED-9 QUOTATION MARK ‟
        0x00AB, // LEFT-POINTING DOUBLE ANGLE QUOTATION MARK «
        0x00BB, // RIGHT-POINTING DOUBLE ANGLE QUOTATION MARK »
        => .double,
        0x2018, // LEFT SINGLE QUOTATION MARK ‘
        0x2019, // RIGHT SINGLE QUOTATION MARK ’
        0x201A, // SINGLE LOW-9 QUOTATION MARK ‚
        0x201B, // SINGLE HIGH-REVERSED-9 QUOTATION MARK ‛
        => .single,
        else => null,
    };
}

test "decode valid UTF-8 sequences" {
    const ascii = try decode("A");
    try std.testing.expectEqual(@as(u21, 'A'), ascii.cp);
    try std.testing.expectEqual(@as(u3, 1), ascii.len);

    const nbsp = try decode("\xC2\xA0");
    try std.testing.expectEqual(@as(u21, 0x00A0), nbsp.cp);
    try std.testing.expectEqual(@as(u3, 2), nbsp.len);
    try std.testing.expect(isNonstandardWhitespace(nbsp.cp));

    const lquote = try decode("\xE2\x80\x9C");
    try std.testing.expectEqual(@as(u21, 0x201C), lquote.cp);
    try std.testing.expectEqual(@as(u3, 3), lquote.len);
    try std.testing.expectEqual(TypographicQuote.double, classifyTypographicQuote(lquote.cp).?);

    const emoji = try decode("\xF0\x9F\x98\x80");
    try std.testing.expectEqual(@as(u21, 0x1F600), emoji.cp);
    try std.testing.expectEqual(@as(u3, 4), emoji.len);
}

test "reject invalid UTF-8 sequences" {
    // Overlong 2-byte
    try std.testing.expectError(error.InvalidUtf8, decode("\xC0\xAF"));
    // Overlong 3-byte
    try std.testing.expectError(error.InvalidUtf8, decode("\xE0\x80\xAF"));
    // Surrogate U+D800
    try std.testing.expectError(error.InvalidUtf8, decode("\xED\xA0\x80"));
    // Beyond U+10FFFF
    try std.testing.expectError(error.InvalidUtf8, decode("\xF4\x90\x80\x80"));
    // Truncated
    try std.testing.expectError(error.InvalidUtf8, decode("\xE2\x80"));
    // Lone continuation
    try std.testing.expectError(error.InvalidUtf8, decode("\x80"));
}
